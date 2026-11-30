BEGIN;
CREATE TABLE webos_accounting.route (
    route uuid PRIMARY KEY DEFAULT gen_random_uuid(), business uuid NOT NULL, source_project uuid NOT NULL, source_book text NOT NULL,
    destination uuid NOT NULL, destination_book text NOT NULL, starting_ordinal bigint NOT NULL CHECK(starting_ordinal>0),
    reference_domain text CHECK(length(btrim(reference_domain)) BETWEEN 1 AND 120),
    UNIQUE(business,source_project,source_book), CHECK(source_project<>destination),
    FOREIGN KEY(business,source_project) REFERENCES webos_teams.project, FOREIGN KEY(business,destination) REFERENCES webos_teams.project
);
CREATE TABLE webos_accounting.account_mapping (
    route uuid REFERENCES webos_accounting.route, source_account text, target_account text NOT NULL, PRIMARY KEY(route,source_account)
);
CREATE TABLE webos_accounting.event (
    event uuid PRIMARY KEY DEFAULT gen_random_uuid(), route uuid NOT NULL REFERENCES webos_accounting.route, source_key text NOT NULL,
    ordinal bigint NOT NULL, kind text NOT NULL, day date NOT NULL, currency text NOT NULL CHECK(currency ~ '^[A-Z]{3}$'),
    memo text NOT NULL, reverses uuid UNIQUE REFERENCES webos_accounting.event,
    UNIQUE NULLS NOT DISTINCT(route,source_key,reverses)
);
CREATE TABLE webos_accounting.event_line (
    event uuid REFERENCES webos_accounting.event, position integer CHECK(position>0), account text NOT NULL,
    amount bigint NOT NULL CHECK(amount BETWEEN -9007199254740991 AND 9007199254740991 AND amount<>0), memo text NOT NULL,
    PRIMARY KEY(event,position)
);
-- A source decision may point at an earlier decision from another configured origin.
-- Historic source IDs present before route creation have no outgoing event.
CREATE TABLE webos_accounting.source_decision (
    route uuid REFERENCES webos_accounting.route, source_key text, signature text NOT NULL, canonical uuid REFERENCES webos_accounting.event,
    PRIMARY KEY(route,source_key)
);
CREATE TABLE webos_accounting.bank_reference (
    business uuid, destination uuid, book text, account text, domain text, reference text, canonical uuid NOT NULL UNIQUE REFERENCES webos_accounting.event,
    PRIMARY KEY(business,destination,book,account,domain,reference), FOREIGN KEY(business,destination) REFERENCES webos_teams.project
);
CREATE TABLE webos_accounting.delivery (
    event uuid PRIMARY KEY REFERENCES webos_accounting.event, owner_subject text NOT NULL, item uuid NOT NULL, ordinal bigint NOT NULL,
    UNIQUE(owner_subject,item,ordinal), FOREIGN KEY(owner_subject,item,ordinal) REFERENCES webos_files.revision
);
ALTER TABLE webos_accounting.route ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.account_mapping ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.event ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.event_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.source_decision ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.bank_reference ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.delivery ENABLE ROW LEVEL SECURITY;

-- Internal interface for a source adapter which has read and validated its accepted revision.
-- Each wire line is [mapped account, signed hundredths, line memo].
CREATE FUNCTION webos_accounting.emit(r webos_accounting.route, source_key text, ordinal bigint, kind text,
    day date, currency text, memo text, lines jsonb, bank text, reference text, undo uuid DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE selected uuid; prior webos_accounting.event; existing jsonb; desired jsonb;
BEGIN
    IF jsonb_typeof(lines) IS DISTINCT FROM 'array' OR jsonb_array_length(lines)<2 OR
        (SELECT sum((l->>1)::numeric) FROM jsonb_array_elements(lines) l)<>0
    THEN RAISE EXCEPTION 'Unbalanced outgoing journal' USING ERRCODE='22023'; END IF;
    IF r.reference_domain IS NOT NULL AND reference IS NOT NULL AND bank IS NOT NULL AND undo IS NULL THEN
        SELECT e.* INTO prior FROM webos_accounting.bank_reference x JOIN webos_accounting.event e ON x.canonical=e.event
          WHERE (x.business,x.destination,x.book,x.account,x.domain,x.reference)=
          (r.business,r.destination,r.destination_book,bank,r.reference_domain,emit.reference);
        IF FOUND THEN
            SELECT jsonb_object_agg(account,amount) INTO existing FROM
                (SELECT l.account,sum(l.amount) amount FROM webos_accounting.event_line l WHERE l.event=prior.event GROUP BY l.account) g;
            SELECT jsonb_object_agg(account,amount) INTO desired FROM
                (SELECT l->>0 account,sum((l->>1)::numeric) amount FROM jsonb_array_elements(lines) l GROUP BY l->>0) g;
            IF (prior.day,prior.currency,existing) IS DISTINCT FROM (day,currency,desired)
                OR EXISTS(SELECT FROM webos_accounting.event WHERE reverses=prior.event)
            THEN RAISE EXCEPTION 'Conflicting bank reference requires review' USING ERRCODE='WF409'; END IF;
            RETURN prior.event;
        END IF;
    END IF;
    INSERT INTO webos_accounting.event(route,source_key,ordinal,kind,day,currency,memo,reverses)
      VALUES(r.route,source_key,ordinal,kind,day,currency,memo,undo) RETURNING event INTO selected;
    INSERT INTO webos_accounting.event_line(event,position,account,amount,memo)
      SELECT selected,n,v->>0,(v->>1)::bigint,coalesce(v->>2,'') FROM jsonb_array_elements(lines) WITH ORDINALITY l(v,n);
    IF r.reference_domain IS NOT NULL AND reference IS NOT NULL AND bank IS NOT NULL AND undo IS NULL THEN
        INSERT INTO webos_accounting.bank_reference VALUES(r.business,r.destination,r.destination_book,bank,r.reference_domain,reference,selected);
    END IF;
    RETURN selected;
END;
$$;

CREATE FUNCTION webos_accounting.journal_for(e webos_accounting.event) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT jsonb_build_object('id','webos-'||e.event,'type','journal','date',e.day,'num','WEBOS-'||e.event,
      'memo',e.memo,'lines',(SELECT jsonb_agg(jsonb_build_object('accountId',l.account,
         'debit',greatest(l.amount,0),'credit',greatest(-l.amount,0),'description',l.memo) ORDER BY l.position)
         FROM webos_accounting.event_line l WHERE l.event=e.event))||
    CASE WHEN e.reverses IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('reversalOf','webos-'||e.reverses) END;
$$;

-- The manager's session resolves the registered destination and its *current* revision
-- inside the same writer transaction as the journal append and delivery receipt.
CREATE FUNCTION webos_accounting.deliver(team uuid, wanted uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_teams.manager(team); r webos_accounting.route; e webos_accounting.event; p webos_teams.project;
    d webos_accounting.delivery; f record; accepted record; b webos_accounting.book; doc jsonb; j jsonb; path text[]; field text[]; body bytea;
BEGIN
    IF NOT webos_files.preview_available('accounting') THEN RAISE EXCEPTION 'Accounting preview unavailable' USING ERRCODE='42501'; END IF;
    PERFORM pg_advisory_xact_lock(4831,0);
    SELECT ev.* INTO e FROM webos_accounting.event ev JOIN webos_accounting.route ch ON ch.route=ev.route
      WHERE ev.event=wanted AND ch.business=team;
    IF NOT FOUND THEN RAISE EXCEPTION 'Event unavailable' USING ERRCODE='42501'; END IF;
    SELECT * INTO STRICT r FROM webos_accounting.route WHERE route=e.route;
    SELECT * INTO STRICT p FROM webos_teams.project WHERE (business,project,kind)=(team,r.destination,'accounting');
    IF p.owner_subject<>who THEN RAISE EXCEPTION 'Destination owner required' USING ERRCODE='42501'; END IF;
    SELECT * INTO d FROM webos_accounting.delivery WHERE event=wanted;
    IF FOUND THEN RETURN d.item::text||'.'||d.ordinal; END IF;
    IF e.reverses IS NOT NULL AND NOT EXISTS(SELECT FROM webos_accounting.delivery WHERE event=e.reverses)
      THEN RAISE EXCEPTION 'Original journal is pending' USING ERRCODE='WF409'; END IF;
    WITH RECURSIVE names(id,parent,path) AS (
        SELECT l.id,l.parent,ARRAY[l.name] FROM webos_files.location l WHERE (l.subject,l.id)=(who,p.item)
        UNION ALL SELECT l.id,l.parent,l.name||n.path FROM webos_files.location l JOIN names n ON n.parent=l.id WHERE l.subject=who
    ) SELECT names.path INTO STRICT path FROM names WHERE parent IS NULL;
    SELECT * INTO STRICT f FROM webos_files.file_info(path);
    SELECT k.* INTO b FROM webos_accounting.snapshot s JOIN webos_accounting.book k USING(snapshot)
      WHERE (s.owner_subject,s.item,s.ordinal,k.local_id)=(who,p.item,f.ordinal,r.destination_book);
    IF NOT FOUND OR coalesce(b.backup_header#>>'{settings,currency}','USD')<>e.currency THEN
        RAISE EXCEPTION 'Destination book or currency changed' USING ERRCODE='WF409'; END IF;
    IF coalesce(b.backup_header#>>'{settings,closeDate}','')>=e.day::text THEN
        RAISE EXCEPTION 'Destination period is closed' USING ERRCODE='WF409'; END IF;
    IF EXISTS(SELECT FROM webos_accounting.event_line l WHERE l.event=wanted AND NOT EXISTS(
       SELECT FROM webos_accounting.record a WHERE (a.book,a.collection,a.id)=(b.book,'accounts',l.account)
         AND coalesce((a.fields->>'active')::boolean,true))) THEN
        RAISE EXCEPTION 'Mapped account is unavailable' USING ERRCODE='WF409'; END IF;
    IF e.reverses IS NOT NULL THEN
        IF NOT EXISTS(SELECT FROM webos_accounting.delivery receipt WHERE receipt.event=e.reverses)
            OR EXISTS(SELECT FROM webos_accounting.record recon WHERE (recon.book,recon.collection)=(b.book,'recons')
              AND recon.fields->>'status'='done' AND (recon.fields->'clearedIds') ? ('webos-'||e.reverses)
              AND recon.fields->>'statementDate'>=e.day::text)
        THEN RAISE EXCEPTION 'Reversal requires the original journal and an open reconciliation date' USING ERRCODE='WF409'; END IF;
    END IF;
    j:=webos_accounting.journal_for(e);
    IF EXISTS(SELECT FROM webos_accounting.record WHERE (book,collection,id)=(b.book,'txns',j->>'id')) THEN
        RAISE EXCEPTION 'Destination journal ID occupied' USING ERRCODE='WF409'; END IF;
    doc:=webos_accounting.export_snapshot(b.snapshot);
    field:=ARRAY['backup','collections','txns'];
    IF b.position>1 THEN field:=ARRAY['books',(b.position-2)::text,'document']||field; END IF;
    body:=convert_to(jsonb_set(doc,field,(doc#>field)||jsonb_build_array(j))::text,'UTF8');
    SELECT * INTO STRICT accepted FROM webos_files.accept_file(path,f.digest,body,encode(sha256(body),'hex'),f.id::text||'.'||f.ordinal);
    INSERT INTO webos_accounting.delivery VALUES(wanted,who,accepted.id,accepted.ordinal);
    RETURN accepted.id::text||'.'||accepted.ordinal;
END;
$$;

-- Later saves must retain each delivered entry in the same location book.
-- The native UI may enrich a journal with nonfinancial store metadata.
CREATE FUNCTION webos_accounting.protect_delivered() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE s bigint;
BEGIN
    SELECT snapshot INTO s FROM webos_accounting.snapshot WHERE (owner_subject,item,ordinal)=(NEW.subject,NEW.id,NEW.ordinal);
    IF EXISTS(SELECT FROM webos_accounting.delivery d JOIN webos_accounting.event e USING(event)
        JOIN webos_accounting.route r ON r.route=e.route WHERE (d.owner_subject,d.item)=(NEW.subject,NEW.id) AND NOT EXISTS(
           SELECT FROM webos_accounting.book b JOIN webos_accounting.record t USING(book)
           WHERE (b.snapshot,b.local_id,t.collection,t.id)=(s,r.destination_book,'txns','webos-'||e.event)
             AND coalesce(b.backup_header#>>'{settings,currency}','USD')=e.currency
             AND t.fields-ARRAY['attachments','createdAt','updatedAt']=
                 webos_accounting.journal_for(e)-ARRAY['id','lines']
             AND (SELECT jsonb_agg(j.fields||jsonb_build_object('accountId',j.account,'debit',j.debit,'credit',j.credit)
                     ORDER BY j.position) FROM webos_accounting.journal_line j WHERE (j.book,j.txn)=(b.book,t.id))=
                 (webos_accounting.journal_for(e)->'lines')))
    THEN RAISE EXCEPTION 'Delivered journal requires a linked correction' USING ERRCODE='WF409'; END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER accounting_protect_journal AFTER INSERT ON webos_files.revision FOR EACH ROW EXECUTE FUNCTION webos_accounting.protect_delivered();
REVOKE ALL ON FUNCTION webos_accounting.emit(webos_accounting.route,text,bigint,text,date,text,text,jsonb,text,text,uuid),
  webos_accounting.journal_for(webos_accounting.event),webos_accounting.deliver(uuid,uuid),webos_accounting.protect_delivered() FROM PUBLIC;
COMMIT;
