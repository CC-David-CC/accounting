BEGIN;

-- Each receipt identifies the previous immutable statement, authenticated
-- subject and exact result snapshot. A retry key is scoped to its signer.
CREATE TABLE webos_accounting.statement_undo (
    book bigint, statement text, actor text NOT NULL REFERENCES webos_identity.subject,
    request uuid NOT NULL, reason text NOT NULL CHECK (reason=btrim(reason) AND length(reason) BETWEEN 1 AND 500),
    result bigint UNIQUE REFERENCES webos_accounting.snapshot,
    PRIMARY KEY(book,statement), UNIQUE(actor,request),
    FOREIGN KEY(book,statement) REFERENCES webos_accounting.bank_statement
);
ALTER TABLE webos_accounting.statement_undo ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION webos_accounting.protect_statements() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE prior webos_accounting.book%ROWTYPE; replacement webos_accounting.book%ROWTYPE;
        old_data jsonb; new_data jsonb; current_snapshot bigint; frozen jsonb;
BEGIN
    SELECT snapshot INTO current_snapshot FROM webos_accounting.snapshot
      WHERE (owner_subject,item,ordinal)=(NEW.subject,NEW.id,NEW.ordinal);
    IF current_snapshot IS NULL THEN RETURN NEW; END IF;
    FOR prior IN SELECT b.* FROM webos_accounting.snapshot s JOIN webos_accounting.book b USING(snapshot)
        WHERE (s.owner_subject,s.item,s.ordinal)=(NEW.subject,NEW.id,NEW.ordinal-1)
          AND EXISTS (SELECT FROM webos_accounting.bank_statement t WHERE t.book=b.book AND t.status='done') LOOP
        SELECT * INTO replacement FROM webos_accounting.book b WHERE b.snapshot=current_snapshot AND
           ((prior.position=1 AND b.position=1) OR (prior.position>1 AND b.position>1 AND b.local_id=prior.local_id));
        IF NOT FOUND OR coalesce(prior.backup_header#>>'{settings,currency}','USD') IS DISTINCT FROM
                        coalesce(replacement.backup_header#>>'{settings,currency}','USD') THEN
            RAISE EXCEPTION 'Preserve the reconciled location and its currency' USING ERRCODE='WF409';
        END IF;
        old_data:=webos_accounting.project_book(prior)#>'{backup,collections}';
        new_data:=webos_accounting.project_book(replacement)#>'{backup,collections}';
        FOR frozen IN SELECT x FROM jsonb_array_elements(old_data->'recons') x WHERE x->>'status'='done' LOOP
            IF NOT EXISTS (SELECT FROM jsonb_array_elements(new_data->'recons') x WHERE x=frozen)
               AND NOT EXISTS (SELECT FROM webos_accounting.statement_undo u
                               WHERE (u.book,u.statement)=(prior.book,frozen->>'id') AND u.result IS NULL) THEN
                RAISE EXCEPTION 'Use the signed undo command for the latest completed statement' USING ERRCODE='WF409';
            END IF;
            IF (SELECT fields->'type' FROM webos_accounting.record WHERE (book,collection,id)=
                    (prior.book,'accounts',frozen->>'accountId')) IS DISTINCT FROM
               (SELECT fields->'type' FROM webos_accounting.record WHERE (book,collection,id)=
                    (replacement.book,'accounts',frozen->>'accountId')) THEN
                RAISE EXCEPTION 'Preserve the reconciled account type' USING ERRCODE='WF409';
            END IF;
        END LOOP;

        IF EXISTS (
            WITH selected AS (SELECT DISTINCT p.txn FROM webos_accounting.bank_statement s
                   JOIN webos_accounting.statement_selection p ON (p.book,p.statement)=(s.book,s.id)
                   WHERE s.book=prior.book AND s.status='done'),
            old_txns AS (SELECT t->>'id' id,t FROM jsonb_array_elements(old_data->'txns') t),
            new_txns AS (SELECT t->>'id' id,t FROM jsonb_array_elements(new_data->'txns') t)
            SELECT FROM selected LEFT JOIN old_txns o ON o.id=selected.txn LEFT JOIN new_txns n ON n.id=selected.txn
             WHERE o.t-ARRAY['createdAt','updatedAt','attachments'] IS DISTINCT FROM n.t-ARRAY['createdAt','updatedAt','attachments']) THEN
            RAISE EXCEPTION 'Use a dated correction for a reconciled transaction' USING ERRCODE='WF409';
        END IF;
    END LOOP;
    RETURN NEW;
END;
$$;
CREATE TRIGGER accounting_protect_statement AFTER INSERT ON webos_files.revision
    FOR EACH ROW EXECUTE FUNCTION webos_accounting.protect_statements();

CREATE FUNCTION webos_accounting.undo_statement(names text[],expected text,location_id text,statement_id text,reason_text text,request_id uuid)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_files.actor_for('replace'); f record; p webos_teams.project%ROWTYPE;
        b webos_accounting.book%ROWTYPE; st webos_accounting.bank_statement%ROWTYPE; receipt record;
        doc jsonb; keypath text[]; body bytea; accepted record;
BEGIN
    IF NOT webos_files.preview_available('accounting') THEN RAISE EXCEPTION 'Accounting preview unavailable' USING ERRCODE='42501'; END IF;
    PERFORM pg_advisory_xact_lock(4831,0);
    SELECT * INTO STRICT f FROM webos_files.file_info(names);
    SELECT * INTO p FROM webos_teams.project WHERE (owner_subject,item,kind)=(who,f.id,'accounting') FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Bound Accounting book required' USING ERRCODE='42501'; END IF;
    PERFORM webos_teams.manager(p.business);
    IF request_id IS NULL OR reason_text IS NULL OR reason_text<>btrim(reason_text) OR length(reason_text) NOT BETWEEN 1 AND 500 THEN
        RAISE EXCEPTION 'Give a reason for undoing the statement' USING ERRCODE='22023';
    END IF;
    SELECT s.item,s.ordinal,k.local_id,u.statement,u.reason,n.ordinal AS accepted INTO receipt
      FROM webos_accounting.statement_undo u JOIN webos_accounting.book k USING(book)
      JOIN webos_accounting.snapshot s ON s.snapshot=k.snapshot JOIN webos_accounting.snapshot n ON n.snapshot=u.result
     WHERE (u.actor,u.request)=(who,request_id);
    IF FOUND THEN
        IF (receipt.item,receipt.item::text||'.'||receipt.ordinal,receipt.local_id,receipt.statement,receipt.reason)
           IS DISTINCT FROM (f.id,expected,location_id,statement_id,reason_text) THEN
            RAISE EXCEPTION 'Undo request already used for a different decision' USING ERRCODE='WF409';
        END IF;
        RETURN f.id::text||'.'||receipt.accepted;
    END IF;
    IF expected IS DISTINCT FROM f.id::text||'.'||f.ordinal THEN
        RAISE EXCEPTION 'Accounting book changed before undo' USING ERRCODE='WF409';
    END IF;
    SELECT k.* INTO b FROM webos_accounting.snapshot s JOIN webos_accounting.book k USING(snapshot)
      WHERE (s.owner_subject,s.item,s.ordinal,k.local_id)=(who,f.id,f.ordinal,location_id);
    SELECT * INTO st FROM webos_accounting.bank_statement WHERE book=b.book AND id=statement_id AND status='done';
    IF NOT FOUND OR EXISTS (SELECT FROM webos_accounting.bank_statement t
          WHERE (t.book,t.account,t.status)=(b.book,st.account,'done') AND t.statement_day>st.statement_day) THEN
        RAISE EXCEPTION 'Only the latest completed statement on this account can be undone' USING ERRCODE='WF409';
    END IF;
    doc:=webos_accounting.export_snapshot(b.snapshot);
    keypath:=CASE WHEN b.position=1 THEN ARRAY['backup','collections','recons']
        ELSE ARRAY['books',(b.position-2)::text,'document','backup','collections','recons'] END;
    doc:=jsonb_set(doc,keypath,(SELECT coalesce(jsonb_agg(v ORDER BY n),'[]')
        FROM jsonb_array_elements(doc#>keypath) WITH ORDINALITY x(v,n) WHERE v->>'id'<>statement_id));
    body:=convert_to(doc::text,'UTF8');
    INSERT INTO webos_accounting.statement_undo(book,statement,actor,request,reason) VALUES(b.book,st.id,who,request_id,reason_text);
    SELECT * INTO STRICT accepted FROM webos_files.accept_file(names,f.digest,body,encode(sha256(body),'hex'),expected);
    UPDATE webos_accounting.statement_undo SET result=(SELECT snapshot FROM webos_accounting.snapshot
        WHERE (owner_subject,item,ordinal)=(who,f.id,accepted.ordinal)) WHERE (book,statement)=(b.book,st.id);
    IF accepted.ordinal<>f.ordinal+1 OR NOT EXISTS (SELECT FROM webos_accounting.statement_undo WHERE book=b.book AND statement=st.id AND result IS NOT NULL)
    THEN RAISE EXCEPTION 'Undo did not produce an accepted Accounting revision'; END IF;
    RETURN f.id::text||'.'||accepted.ordinal;
END;
$$;
REVOKE ALL ON FUNCTION webos_accounting.protect_statements(),webos_accounting.undo_statement(text[],text,text,text,text,uuid) FROM PUBLIC;
COMMIT;
