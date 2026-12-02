"""Rehearse native statement saves on a disposable PostgreSQL restore with an enrolled account."""
import hashlib
import base64
import json
import secrets
import sys
import time
from contextlib import contextmanager
from copy import deepcopy
from pathlib import Path
from uuid import uuid4

import psycopg


def run(database, *, catalog=False, retirement=False, migration=None, corpus=None):
    if retirement:
        expected,count = ('webos_qa_retired_invoicing_package01',235) if migration else ('webos_qa_retired_accounting_package01',236)
        if database!=expected:
            raise ValueError('Use the isolated Accounting retirement restore')
    elif not database.startswith("webos_qa_"):
        raise ValueError("Select a disposable webos_qa_ database")
    with psycopg.connect(dbname=database) as db:
        sql = db.execute
        sql("SET LOCAL statement_timeout='65s'")
        if retirement:
            assert sql('SELECT count(*) FROM webos_release.migration').fetchone()==(count,)
            if migration:
                sql('SET LOCAL ROLE webos_live_migrator')
                sql(migration)
                sql('RESET ROLE')

        def identity(subject=None):
            if subject is None:
                subject='user:'+str(uuid4())
                sql('INSERT INTO webos_identity.account(subject,username,password_hash,created) VALUES(%s,%s,%s,1)',
                    (subject,'qaacct'+uuid4().hex[:12],'unusable'))
            sid, x, y = str(uuid4()), secrets.token_urlsafe(32), secrets.token_urlsafe(32)
            sql("""INSERT INTO webos_identity.registered_session(token_digest,sid,subject,account_generation,deadline,key_x,key_y)
                SELECT %s,%s,subject,generation,%s,%s,%s FROM webos_identity.account WHERE subject=%s""",
                (secrets.token_urlsafe(32), sid, int(time.time()) + 900, x, y, subject))
            return subject,sid,x,y

        if retirement:
            owner=identity()
            producer=identity()
        else:
            subject, = sql("""SELECT p.subject FROM webos_files.app_preview p
                JOIN webos_teams.enrolled USING(subject) JOIN webos_identity.account USING(subject)
                WHERE p.app='accounting' AND NOT disabled ORDER BY p.subject LIMIT 1""").fetchone()
            owner=identity(subject)
        subject=owner[0]
        tree, admission = sql("""SELECT t.epoch::text,a.epoch::text FROM webos_files.tree_authority t
            CROSS JOIN webos_files.admission_authority a""").fetchone()

        @contextmanager
        def signed(role="webos_live_files", principal=owner, ready=True):
            with db.transaction():
                sql(psycopg.sql.SQL("SET LOCAL ROLE {}").format(psycopg.sql.Identifier(role)))
                assert sql("SELECT rolsuper,rolbypassrls FROM pg_roles WHERE rolname=current_user").fetchone() == (False, False)
                for name, value in zip(("subject","session","key_x","key_y","tree_epoch","admission_epoch"),
                                       (*principal,tree,admission),strict=True):
                    sql("SELECT set_config(%s,%s,true)", ("webos_files." + name, value))
                if retirement and ready and role=='webos_live_files' and sql('SELECT webos_files.open_home()').fetchone()==('pending',):
                    sql("SELECT webos_files.finish_tree_home(ARRAY['Documents'])")
                yield
                sql("RESET ROLE")

        books = sql("""SELECT count(*),count(*) FILTER (WHERE webos_accounting.export_snapshot(s.snapshot)=
            convert_from(c.bytes,'UTF8')::jsonb) FROM webos_accounting.snapshot s JOIN webos_files.revision v
            ON (v.subject,v.id,v.ordinal)=(s.owner_subject,s.item,s.ordinal) JOIN webos_files.content c USING(digest)""").fetchone()
        assert books[0] == books[1]
        collections = {k: [] for k in sql("SELECT webos_accounting.collections()").fetchone()[0]}
        collections["accounts"] = [{"id": k, "type": t} for k,t in [
            ("checking","bank"),("savings","bank"),("card","creditCard"),("meals","expense")]]
        if corpus is None:
            corpus = json.loads(Path(__file__).with_name("statement-postings.json").read_text())
        collections["accounts"].extend({"id":v,"role":k,"type":"income"} for k,v in corpus["roles"].items())
        collections["accounts"].append({"id":"income-saved","type":"income"})
        collections["items"] = corpus["items"]
        collections["taxRates"] = corpus["taxRates"]
        txns = [
            {"id":"a","type":"deposit","date":"2027-05-04","accountId":"checking","lines":[{"accountId":"meals","amount":10000}]},
            {"id":"b","type":"expense","date":"2027-05-05","accountId":"checking","lines":[{"accountId":"meals","amount":2000}]},
            {"id":"c","type":"transfer","date":"2027-06-02","fromId":"checking","toId":"savings","amount":1500},
            {"id":"d","type":"expense","date":"2027-05-10","accountId":"card","lines":[{"accountId":"meals","amount":1799}]}]
        collections["txns"] = txns + [row["transaction"] for row in corpus["cases"]]
        def statement(key, account, day, opening, ending, amounts):
            return {"id":key, "accountId":account, "statementDate":day, "endingBalance":ending,
                    "beginningBalance":opening, "status":"done", "amounts":dict(amounts), "clearedIds":list(dict(amounts)),
                    "finishedAt":1822000000000}
        records = [
            statement("checking-may","checking","2027-05-31",0,8000,[("b",-2000),("a",10000)]),
            statement("savings-june","savings","2027-06-30",0,1500,[("c",1500)]),
            statement("card-may","card","2027-05-31",0,1799,[("d",-1799)]),
            statement("checking-june","checking","2027-06-30",8000,6500,[("c",-1500)]),
            {"id":"open","accountId":"checking","statementDate":"2027-07-31","status":"draft",
             "endingBalance":6500,"clearedIds":[],"adjustmentId":None,"amounts":None}]
        records[0]["adjustmentId"] = None
        doc = {"app":"accounting","version":1,"projectId":str(uuid4()),
               "backup":{"format":"puter-bookkeeping-backup","version":1,"settings":{"currency":"USD"},
                         "collections":collections}}
        if retirement:
            evidence=('Original statement evidence '+uuid4().hex).encode()
            attachment='attachments/a/Statement evidence.txt'
            txns[0]['attachments']=[{'name':'Statement evidence.txt','path':attachment,'size':len(evidence),'type':'text/plain'}]
            doc['files']={attachment:base64.b64encode(evidence).decode()}
        path = ["Statement rehearsal " + str(uuid4()) + ".accountingbook"]
        item = uuid4()
        title = "Catalog statement rehearsal"
        team = uuid4()
        def revision(row):
            return f"{row[0]}.{row[1]}"
        def catalog_info(row):
            project, _, accepted, digest, size = row[:5]
            return project, int(accepted.split(".")[1]), digest, size
        def current_info():
            if catalog:
                return catalog_info(sql("SELECT * FROM webos_accounting.open_project(%s,NULL)",(item,)).fetchone())
            return sql("SELECT * FROM webos_files.file_info(%s)",(path,)).fetchone()
        def open_edition(row):
            if catalog:
                opened = sql("SELECT * FROM webos_accounting.open_project(%s,%s)",(item,revision(row))).fetchone()
                assert catalog_info(opened) == row
                assert hashlib.sha256(opened[5]).hexdigest() == row[2]
                return json.loads(opened[5])
            return json.loads(sql("SELECT webos_accounting.open_native(%s,%s,%s)",(path,*row[:2])).fetchone()[0])
        def save(body, previous=None):
            raw = json.dumps(body).encode()
            if catalog:
                return catalog_info(sql("SELECT * FROM webos_accounting.save_project(%s,%s,%s,%s)",
                                        (item,title,revision(previous) if previous else None,raw)).fetchone())
            return sql("SELECT * FROM webos_files.accept_file(%s,%s,%s,%s,%s)",
                       (path, previous[2] if previous else None, raw, hashlib.sha256(raw).hexdigest(),
                        revision(previous) if previous else None)).fetchone()
        with signed():
            sql("SELECT webos_teams.create_business(%s,'Statement rehearsal')",(team,))
            initial = save(doc)
            if catalog:
                assert save(doc) == initial
                assert open_edition(initial) == doc
                assert [item, title, revision(initial)] in [
                    list(row[:3]) for row in sql("SELECT * FROM webos_accounting.list_projects(NULL)")]
            else:
                assert sql("SELECT webos_accounting.statement_bound(%s,%s)",(path,revision(initial))).fetchone()[0]
                sql("SELECT webos_accounting.bind_book(%s,%s,%s)",(team,path,revision(initial)))
                assert sql("SELECT webos_accounting.statement_bound(%s,%s)",(path,revision(initial))).fetchone()[0]
        if catalog:
            with signed("webos_live_migrator"):
                sql("SELECT webos_accounting.bind_app_book(%s,%s,%s)",(team,item,revision(initial)))
        with signed():
            collections["recons"] = records
            closing_failures = []
            def wrong_close(label, edit):
                candidate = deepcopy(doc)
                edit(candidate["backup"]["collections"])
                try:
                    with db.transaction():
                        save(candidate, initial)
                except psycopg.Error as exc:
                    assert exc.sqlstate == "22023", (label,str(exc))
                else:
                    raise AssertionError(label)
                closing_failures.append(label)
            wrong_close("balanced total with wrong per-entry amounts",
                        lambda c:c["recons"][0]["amounts"].update(a=9999,b=-1999))
            wrong_close("clearing a later transaction",lambda c:c["txns"][1].update(date="2027-06-01"))
            wrong_close("clearing a voided transaction",lambda c:c["txns"][1].update(voided=True))
            wrong_close("clearing an absent transaction",lambda c:c["txns"].pop(0))
            wrong_close("transaction belongs to another account",lambda c:c["txns"][0].update(accountId="savings"))
            wrong_close("clearing a nonposting estimate",lambda c:c["txns"][1].update(type="estimate"))
            saved = save(doc, initial)
            assert saved[1] == 2
            assert open_edition(saved) == doc
        rejected = []
        def denial(name, mutate, previous=saved, state="22023"):
            proposed = deepcopy(doc)
            mutate(proposed["backup"]["collections"]["recons"])
            try:
                with signed():
                    save(proposed, previous)
            except psycopg.Error as exc:
                if exc.sqlstate != state:
                    raise AssertionError((name,exc.sqlstate,str(exc))) from exc
            else:
                raise AssertionError("Accepted " + name)
            rejected.append(name)

        denial("one cent out",lambda r:r[0].update(endingBalance=8001))
        denial("incorrect opening",lambda r:r[3].update(beginningBalance=7999))
        denial("card sign",lambda r:r[2].update(endingBalance=-1799))
        denial("duplicate pick",lambda r:r[0]["clearedIds"].append("a"))
        denial("missing frozen amount",lambda r:r[0]["amounts"].pop("a"))
        denial("extra frozen amount",lambda r:r[0]["amounts"].update(extra=1))
        denial("wrong adjustment",lambda r:r[0].update(adjustmentId="d"))
        denial("zero frozen amount",lambda r:r[0]["amounts"].update(a=0))
        denial("fractional amount",lambda r:r[0]["amounts"].update(a=10000.5))
        denial("unsafe integer",lambda r:r[0].update(endingBalance=9007199254740992))
        denial("string amount",lambda r:r[0]["amounts"].update(a="10000"))
        denial("nonexistent account",lambda r:r[0].update(accountId="another-book"))
        denial("expense account statement",lambda r:r[0].update(accountId="meals"))
        denial("impossible date",lambda r:r[0].update(statementDate="2027-02-30"))
        denial("second statement on same day",lambda r:r[3].update(statementDate="2027-05-31"))
        denial("second draft for account",lambda r:r.append(dict(r[-1],id="second")))
        denial("same payment in two periods",lambda r:r.append(statement("again","checking","2027-08-31",6500,16500,[("a",10000)])))
        denial("stale revision",lambda r:r[-1].update(endingBalance=1),initial,"WF409")
        with signed():
            assert current_info() == saved
            assert open_edition(saved) == doc
            for table in ("bank_statement","statement_selection","statement_amount","statement_undo"):
                assert not sql("""SELECT has_table_privilege(current_user,%s,'SELECT,INSERT,UPDATE,DELETE')""",
                               ("webos_accounting."+table,)).fetchone()[0]
        identity = sql("""SELECT s.snapshot,b.book FROM webos_accounting.snapshot s JOIN webos_accounting.book b USING(snapshot)
                         WHERE s.item=%s AND s.ordinal=%s""", saved[:2]).fetchone()
        for case in corpus["cases"]:
            effects = dict(sql("""SELECT id,amount FROM webos_accounting.record a
                CROSS JOIN LATERAL (SELECT webos_accounting.statement_movement(a.book,%s,a.id) AS amount) q
                WHERE book=%s AND collection='accounts' AND amount<>0""",
                (case["transaction"]["id"],identity[1])).fetchall())
            assert effects == case["expected"], (case["transaction"]["type"],effects,case["expected"])
        count = sql("""SELECT (SELECT count(*) FROM webos_accounting.bank_statement WHERE book=%s),
             (SELECT count(*) FROM webos_accounting.statement_selection WHERE book=%s),
             (SELECT count(*) FROM webos_accounting.statement_amount WHERE book=%s)""", (identity[1],)*3).fetchone()
        assert count == (5,5,5)
        assert not sql("""SELECT EXISTS(SELECT FROM webos_accounting.record WHERE book=%s AND collection='recons'
                       AND (fields ? 'clearedIds' OR jsonb_typeof(fields->'amounts')='object'))""",(identity[1],)).fetchone()[0]
        protected = []
        def forbidden_change(name, edit, state="WF409"):
            altered = deepcopy(doc)
            edit(altered["backup"])
            try:
                with signed():
                    save(altered, saved)
            except psycopg.Error as exc:
                assert exc.sqlstate == state, (name,str(exc))
            else:
                raise AssertionError(name)
            protected.append(name)
        forbidden_change("remove latest via ordinary Save", lambda b:b["collections"]["recons"].pop(3))
        forbidden_change("exchange two frozen amounts with the same total",
                         lambda b:b["collections"]["recons"][0]["amounts"].update(a=9900,b=-1900),"22023")
        forbidden_change("change completion timestamp", lambda b:b["collections"]["recons"][0].update(finishedAt=5))
        forbidden_change("change a settled transaction", lambda b:b["collections"]["txns"][0]["lines"][0].update(amount=5000),"22023")
        forbidden_change("delete a settled transaction", lambda b:b["collections"]["txns"].pop(1),"22023")
        forbidden_change("change book currency", lambda b:b["settings"].update(currency="JPY"))

        denial("new statement inserted before an accepted close",
               lambda r:r.append(statement("backdated","checking","2027-04-30",0,0,[])))
        key = uuid4()
        reason = "Selected the June transfer before receiving the bank statement"
        def undo(statement="checking-june", expected=None, request=key, note=reason):
            command = "undo_app_statement" if catalog else "undo_statement"
            return sql(psycopg.sql.SQL("SELECT webos_accounting.{}(%s,%s,%s,%s,%s,%s)").format(psycopg.sql.Identifier(command)),
                       (item if catalog else path, expected or revision(saved), "@primary", statement, note, request)).fetchone()[0]
        def refuse_undo(label, state, **arguments):
            try:
                with signed():
                    undo(**arguments)
            except psycopg.Error as exc:
                assert exc.sqlstate == state, (label,str(exc))
            else:
                raise AssertionError(label)
            protected.append(label)
        refuse_undo("earlier statement", "WF409", statement="checking-may")
        refuse_undo("stale undo", "WF409", expected=revision(initial))
        refuse_undo("missing reason","22023",note="")
        sql("UPDATE webos_teams.member SET role='worker' WHERE business=%s AND subject=%s",(team,subject))
        refuse_undo("worker cannot undo a finished statement", "42501")
        sql("UPDATE webos_teams.member SET role='manager' WHERE business=%s AND subject=%s",(team,subject))
        with signed():
            receipt = undo()
            assert receipt == f"{saved[0]}.3"
            assert undo() == receipt
            undo_edition = current_info()
            reopened = open_edition(undo_edition)
        refuse_undo("reuse undo key for different reason","WF409",note="Another decision")
        refuse_undo("second undo from stale edition","WF409",request=uuid4())
        sql("UPDATE webos_teams.member SET role='worker' WHERE business=%s AND subject=%s",(team,subject))
        refuse_undo("revoked manager cannot replay a receipt","42501")
        expected = deepcopy(doc)
        expected["backup"]["collections"]["recons"].pop(3)
        assert reopened == expected
        audit = sql("""SELECT u.actor,u.reason,u.statement,s.ordinal FROM webos_accounting.statement_undo u
                       JOIN webos_accounting.snapshot s ON s.snapshot=u.result WHERE u.request=%s""",(key,)).fetchall()
        assert audit == [(subject,reason,"checking-june",3)]

        sql("UPDATE webos_teams.member SET role='manager' WHERE business=%s AND subject=%s",(team,subject))
        source_bytes = b"Synthetic settlement decision for the closed-statement regression."
        with signed(principal=producer if retirement else owner):
            source, *_ = sql("SELECT * FROM webos_files.accept_file(%s,NULL,%s,%s,NULL)",
                             (["Reversal source " + str(uuid4()) + ".txt"],source_bytes,
                              hashlib.sha256(source_bytes).hexdigest())).fetchone()
        source_project, = sql("""INSERT INTO webos_teams.project(business,owner_subject,item,kind)
                          VALUES(%s,%s,%s,'reversal-fixture') RETURNING project""",(team,producer[0] if retirement else subject,source)).fetchone()
        route, = sql("""INSERT INTO webos_accounting.route(business,source_project,source_book,
                          destination,destination_book,starting_ordinal,purpose)
                        SELECT %s,%s,'fixture',project,'@primary',1,'reversal-fixture' FROM webos_teams.project
                        WHERE business=%s AND item=%s RETURNING route""",(team,source_project,team,saved[0])).fetchone()

        def emit(kind, day, amount, original=None):
            return sql("""SELECT webos_accounting.emit(r,%s,1,%s,%s,'USD','Statement reversal fixture',
                            %s::jsonb,NULL,NULL,%s) FROM webos_accounting.route r WHERE route=%s""",
                       (kind,kind,day,json.dumps([["checking",amount,""],["meals",-amount,""]]),original,route)).fetchone()[0]

        original = emit("original", "2027-07-01", 13000)
        original_id = "webos-" + str(original)
        with signed():
            posted, = sql("SELECT webos_accounting.deliver(%s,%s)",(team,original)).fetchone()
            assert posted == f"{saved[0]}.4"
            current = current_info()
            closed = open_edition(current)
            closed["backup"]["collections"]["recons"][-1] = statement("open","checking","2027-07-31",8000,21000,[(original_id,13000)])
            accepted_close = save(closed, current)

        refused_reversal_dates = []
        for day in ("2027-07-15", "2027-07-31"):
            try:
                with db.transaction():
                    event = emit("reversal",day,-13000,original)
                    with signed():
                        sql("SELECT webos_accounting.deliver(%s,%s)",(team,event))
            except psycopg.Error as exc:
                assert exc.sqlstate == "WF409" and "open reconciliation date" in str(exc), str(exc)
                refused_reversal_dates.append(day)
            else:
                raise AssertionError("Posted a reversal within the completed statement")
            with signed():
                assert current_info() == accepted_close

        try:
            with db.transaction():
                partial = emit("partial-refund","2027-07-31",-2500)
                sql("INSERT INTO webos_accounting.prerequisite(event,required,guard_reconciliation) VALUES(%s,%s,true)",
                    (partial,original))
                with signed():
                    sql("SELECT webos_accounting.deliver(%s,%s)",(team,partial))
        except psycopg.Error as exc:
            assert exc.sqlstate == "WF409" and "open reconciliation date" in str(exc), str(exc)
        else:
            raise AssertionError("Posted a linked partial refund within the completed statement")
        with signed():
            assert current_info() == accepted_close

        reversal = emit("reversal","2027-08-01",-13000,original)
        with signed():
            reversal_receipt, = sql("SELECT webos_accounting.deliver(%s,%s)",(team,reversal)).fetchone()
            assert reversal_receipt == f"{saved[0]}.6"
            assert sql("SELECT webos_accounting.deliver(%s,%s)",(team,reversal)).fetchone()[0] == reversal_receipt
            reversed_edition = current_info()
            latest = open_edition(reversed_edition)
        before, after = (edition["backup"]["collections"] for edition in (closed,latest))
        assert before["recons"] == after["recons"] and after["txns"][:-1] == before["txns"]
        assert after["txns"][-1]["reversalOf"] == original_id
        if catalog:
            assert sql("""SELECT count(*),count(*) FILTER (WHERE codec='accounting/1-json-1')
                          FROM webos_files.revision WHERE (subject,id)=(%s,%s)""",(subject,item)).fetchone() == (6,6)
            assert not sql("SELECT EXISTS(SELECT FROM webos_files.location WHERE (subject,id)=(%s,%s))",
                           (subject,item)).fetchone()[0]
        retirement_checks=[]
        if retirement:
            def one(query,*args):
                return sql(query,args).fetchone()[0]

            def check(label,result):
                assert result,label
                retirement_checks.append(label)

            def reject(label,state,action):
                try:
                    with db.transaction():
                        action()
                except psycopg.Error as exc:
                    assert exc.sqlstate==state,(label,str(exc))
                else:
                    raise AssertionError(label)
                retirement_checks.append(label)

            def renewal(query,*args):
                with db.transaction():
                    sql('SET LOCAL ROLE webos_live_renewal')
                    assert sql('SELECT rolsuper,rolbypassrls FROM pg_roles WHERE rolname=current_user').fetchone()==(False,False)
                    result=one(query,*args)
                    sql('RESET ROLE')
                    return result

            def ordinals(row):
                return [r[0] for r in sql('SELECT ordinal FROM webos_files.revision WHERE (subject,id)=(%s,%s) ORDER BY ordinal',
                                           (subject,row[0]))]

            def checked_revision(row):
                body=one('SELECT webos_files.revision_bytes(%s,%s,%s)',subject,*row[:2])
                assert (hashlib.sha256(body).hexdigest(),len(body))==row[2:4],row
                return json.loads(body)

            def due():
                return renewal('SELECT webos_credit.process_due(%s,%s)',subject,deadline)

            def purge():
                return renewal('SELECT webos_credit.purge_retired_files(%s)',subject)

            with signed():
                current_path,current_item=path,item
                private=deepcopy(latest)
                raw=('Draft estimate attachment '+uuid4().hex).encode()
                draft_file='attachments/estimate-draft/Draft.txt'
                private['files'][draft_file]=base64.b64encode(raw).decode()
                private['backup']['collections']['txns'].append({
                    'id':'estimate-draft','type':'estimate','date':'2027-08-02','lines':[],
                    'attachments':[{'name':'Draft.txt','path':draft_file,'size':len(raw),'type':'text/plain'}]})
                abandoned=save(private,reversed_edition)
                cleaned=save(latest,abandoned)
                path,item=['Unused Accounting destination.accountingbook'],uuid4()
                empty=deepcopy(doc)
                empty['projectId']=str(uuid4())
                empty['files']={}
                empty['backup']['collections']['txns']=[]
                empty['backup']['collections']['recons']=[records[-1]]
                unused=save(empty)
                if not catalog:
                    unused_project=one('SELECT webos_accounting.bind_book(%s,%s,%s)',team,path,revision(unused))
                reject('Files runtime cannot delete private Accounting editions','42501',lambda:one(
                    'SELECT webos_accounting.purge_private_project(%s,%s)',subject,unused[0]))
            if catalog:
                with signed('webos_live_migrator'):
                    unused_project=one('SELECT webos_accounting.bind_app_book(%s,%s,%s)',team,item,revision(unused))
            path,item=current_path,current_item
            dormant_route=one("""INSERT INTO webos_accounting.route(business,source_project,source_book,
                destination,destination_book,starting_ordinal,purpose) VALUES(%s,%s,'dormant',%s,'@primary',1,'reversal-fixture') RETURNING route""",
                team,source_project,unused_project)
            sql('INSERT INTO webos_accounting.account_mapping VALUES(%s,%s,%s)',(dormant_route,'bank','checking'))
            reject('Renewal cannot purge an active Accounting destination','42501',purge)

            pending=emit('later-posting','2027-08-15',1000)
            one('SELECT webos_credit.finish_signup(%s)',subject)
            charge=str(uuid4())
            one("SELECT webos_ledger.reserve_charge(%s,%s,9801,'Synthetic prior charge')",charge,subject)
            one("SELECT webos_ledger.finish_charge(%s,%s,'posted')",charge,subject)
            deadline=one('UPDATE webos_credit.account_lifetime SET paid_through='
                         'floor(extract(epoch FROM clock_timestamp()))-60 WHERE subject=%s RETURNING paid_through',subject)
            check('A pending posting from another owner defers retirement of the Accounting destination',due()=='deferred'
                  and not one('SELECT disabled FROM webos_identity.account WHERE subject=%s',subject))
            with signed(principal=producer):
                reject('Source owner cannot post into the destination owner’s book','42501',lambda:one(
                    'SELECT webos_accounting.deliver(%s,%s)',team,pending))
            with signed():
                delivered=one('SELECT webos_accounting.deliver(%s,%s)',team,pending)
                assert one('SELECT webos_accounting.deliver(%s,%s)',team,pending)==delivered
                delivered_edition=current_info()
                check('The original destination manager posts the pending event exactly once',delivered==revision(delivered_edition))
            check('Retirement succeeds after pending delivery and remains idempotent',due()=='retiring' and due()=='skipped')
            reject('A producer cannot enqueue work for the retired Accounting destination','WF409',lambda:emit('after-expiry','2027-08-16',2000))
            check('The internal posting route did not expose an archive of the entire book',not one(
                  "SELECT EXISTS(SELECT FROM webos_teams.retired_project_entry WHERE subject=%s AND kind='accounting')",subject))
            swept=purge()
            assert (swept['removed'],swept['preserved'],swept['deferred'])==(1,1,0),swept
            sql('SET CONSTRAINTS ALL IMMEDIATE')
            history=(initial,saved,undo_edition,current,accepted_close,reversed_edition,delivered_edition)
            retained_ordinals=ordinals(delivered_edition)
            check('Only financial transitions and posting receipts keep their editions',retained_ordinals==[r[1] for r in history]
                  and abandoned[1] not in retained_ordinals and cleaned[1] not in retained_ordinals)
            for row in history:
                checked_revision(row)
            retirement_checks.append('Every retained Accounting edition reconstructs its exact accepted bytes')
            frozen=checked_revision(accepted_close)['backup']['collections']['recons'][-1]
            check('The closed statement keeps the exact USD 210 balance and signed transfer selection',
                  frozen['endingBalance']==21000 and frozen['amounts']=={original_id:13000})
            check('The undo still identifies the original closed statement, signer and accepted result',
                  one('SELECT count(*) FROM webos_accounting.statement_undo u JOIN webos_accounting.snapshot s ON s.snapshot=u.result '
                      'WHERE u.request=%s AND u.actor=%s AND u.reason=%s AND s.ordinal=3',key,subject,reason)==1)
            check('Original, reversal and later delivery receipts retain their exact destination ordinals',sql(
                  'SELECT event,ordinal FROM webos_accounting.delivery WHERE event IN (%s,%s,%s) ORDER BY ordinal',
                  (original,reversal,pending)).fetchall()==[(original,current[1]),(reversal,reversed_edition[1]),(pending,delivered_edition[1])])
            check('Private unused draft book and route mapping are removed',not ordinals(unused)
                  and not one('SELECT EXISTS(SELECT FROM webos_accounting.route WHERE route=%s)',dormant_route)
                  and not one('SELECT EXISTS(SELECT FROM webos_accounting.account_mapping WHERE route=%s)',dormant_route))
            check('All retained original bytes still match after cleanup',
                  one('SELECT bytes FROM webos_files.content WHERE digest=%s',hashlib.sha256(evidence).hexdigest())==evidence)
            check('Unreferenced draft attachment bytes are removed',
                  not one('SELECT EXISTS(SELECT FROM webos_files.content WHERE digest=%s)',hashlib.sha256(raw).hexdigest()))
            check('Repeated cleanup leaves the same evidence',purge()==dict(
                removed=0,directories=0,content=0,preserved=swept['preserved'],deferred=0))
            with signed(principal=producer):
                if catalog:
                    reject('Another account cannot reopen a retained private book','WF404',lambda:open_edition(saved))
                else:
                    check('Another account cannot reopen a retained private book',
                          one('SELECT webos_accounting.open_native(%s,%s,%s)',path,*saved[:2]) is None)
            with signed(ready=False):
                reject('Former owner’s signed session cannot reopen Files or undo a statement','42501',lambda:undo())
        db.rollback()
        result={"route":"catalog" if catalog else "My Files",
               "historicalEditionsMatched":books[0],"invalidNewClearings":closing_failures,"sourceDocumentCases":len(corpus["cases"]),"signedNativeRoundTrip":True,"statementHeaders":count[0],
               "orderedSelections":count[1],"frozenAmounts":count[2],"rejected":rejected,
               "revisionUnchangedAfterFailures":True,"protectedTransitions":protected,"undo":{
               "acceptedRevision":3,"idempotentRetry":True,"auditRows":len(audit),"otherTransactionsAndStatementsPreserved":True},
               "reversalDates":{"blocked":refused_reversal_dates,"partialRefundBlocked":"2027-07-31","accepted":"2027-08-01",
                                "closedStatementPreserved":True,"idempotentRetry":True},
               "testDataRolledBack":True}
        if retirement:
            return dict(result,retirementChecks=retirement_checks,count=len(retirement_checks))
        print(json.dumps(result,indent=2))


if __name__ == "__main__":
    run(sys.argv[1], catalog="--catalog" in sys.argv[2:])
