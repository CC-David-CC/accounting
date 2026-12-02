BEGIN;

-- Queueing and retirement share the destination account row. A producer
-- that committed first leaves a visible event for the retirement check.
CREATE FUNCTION webos_accounting.lock_posting_destination() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE destination_owner text;
BEGIN
    SELECT a.subject INTO destination_owner
    FROM webos_accounting.route r JOIN webos_teams.project p ON (p.business,p.project)=(r.business,r.destination)
    JOIN webos_identity.account a ON a.subject=p.owner_subject
    WHERE r.route=NEW.route
    FOR SHARE OF a;
    IF NOT FOUND OR EXISTS(SELECT FROM webos_ledger.retired r WHERE r.subject=destination_owner) THEN
        RAISE EXCEPTION 'The Accounting destination account has retired' USING ERRCODE='WF409';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION webos_accounting.lock_posting_destination() FROM PUBLIC;
CREATE TRIGGER lock_accounting_posting_destination BEFORE INSERT ON webos_accounting.event
FOR EACH ROW EXECUTE FUNCTION webos_accounting.lock_posting_destination();

-- Keep the current destination manager able to post every accepted delivery
-- before an exhausted account can retire. Funded renewals never enter this gate.
CREATE FUNCTION webos_accounting.wait_for_postings() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF EXISTS(
        SELECT FROM webos_teams.project p JOIN webos_accounting.route r
          ON (r.business,r.destination)=(p.business,p.project)
        JOIN webos_accounting.event e USING(route)
        WHERE p.owner_subject=NEW.subject AND p.kind='accounting'
          AND NOT EXISTS(SELECT FROM webos_accounting.delivery d WHERE d.event=e.event)
    ) THEN
        RAISE EXCEPTION 'Accepted Accounting postings are still awaiting delivery' USING ERRCODE='P4805';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION webos_accounting.wait_for_postings() FROM PUBLIC;
CREATE TRIGGER wait_for_accounting_postings BEFORE INSERT ON webos_ledger.retired
FOR EACH ROW EXECUTE FUNCTION webos_accounting.wait_for_postings();

-- Derive historical boundaries from stored financial records. Draft
-- reconciliations and nonposting estimates do not hold a private edition.
CREATE FUNCTION webos_accounting.evidence_fingerprint(edition bigint) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    WITH evidence AS (
        SELECT b.local_id,'transaction' AS kind,r.id,
               jsonb_build_array(b.local_id,b.backup_header#>'{settings,currency}',r.id,r.fields,
                    (SELECT jsonb_agg(jsonb_build_array(l.position,l.account,l.debit,l.credit,l.fields) ORDER BY l.position)
                     FROM webos_accounting.journal_line l WHERE (l.book,l.txn)=(b.book,r.id)),
                    (SELECT jsonb_agg(jsonb_build_array(a.position,a.name,a.digest,a.fields) ORDER BY a.position)
                     FROM webos_accounting.attachment a WHERE (a.book,a.txn)=(b.book,r.id))) AS facts
        FROM webos_accounting.book b JOIN webos_accounting.record r USING(book)
        WHERE b.snapshot=edition AND r.collection='txns' AND r.fields->>'type' NOT IN ('estimate','purchaseOrder')
        UNION ALL
        SELECT b.local_id,'closed statement',s.id,
               jsonb_build_array(b.local_id,b.backup_header#>'{settings,currency}',s.id,s.account,s.statement_day,
                    s.opening_units,s.ending_units,s.adjustment,r.fields,
                    (SELECT jsonb_agg(p.txn ORDER BY p.position) FROM webos_accounting.statement_selection p
                     WHERE (p.book,p.statement)=(b.book,s.id)),
                    (SELECT jsonb_object_agg(a.txn,a.units) FROM webos_accounting.statement_amount a
                     WHERE (a.book,a.statement)=(b.book,s.id)))
        FROM webos_accounting.book b JOIN webos_accounting.bank_statement s USING(book)
        JOIN webos_accounting.record r ON (r.book,r.collection,r.id)=(b.book,'recons',s.id)
        WHERE b.snapshot=edition AND s.status='done'
    )
    SELECT encode(sha256(convert_to(jsonb_agg(jsonb_build_array(e.kind,e.facts)
                 ORDER BY e.local_id,e.kind,e.id)::text,'UTF8')),'hex') FROM evidence e
$$;
REVOKE ALL ON FUNCTION webos_accounting.evidence_fingerprint(bigint) FROM PUBLIC;

CREATE VIEW webos_accounting.receipt_editions AS
WITH boundaries AS (
    SELECT s.owner_subject,s.item,s.ordinal,webos_accounting.evidence_fingerprint(s.snapshot) AS evidence,
           lag(webos_accounting.evidence_fingerprint(s.snapshot)) OVER (
              PARTITION BY s.owner_subject,s.item ORDER BY s.ordinal) AS previous
    FROM webos_accounting.snapshot s
)
SELECT owner_subject AS subject,item,ordinal FROM boundaries WHERE evidence IS DISTINCT FROM previous
UNION
SELECT s.owner_subject,s.item,s.ordinal FROM webos_accounting.statement_undo u
JOIN webos_accounting.book b USING(book) JOIN webos_accounting.snapshot s ON s.snapshot=b.snapshot
UNION
SELECT s.owner_subject,s.item,s.ordinal FROM webos_accounting.statement_undo u
JOIN webos_accounting.snapshot s ON s.snapshot=u.result
UNION
SELECT owner_subject,item,ordinal FROM webos_accounting.delivery;
REVOKE ALL ON webos_accounting.receipt_editions FROM PUBLIC;

-- A never-used route and its chart mapping may be removed with a private
-- destination. An existing source decision or other FK still holds its binding.
CREATE FUNCTION webos_accounting.release_unused_destination_routes() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE routes uuid[];
BEGIN
    IF NOT EXISTS(SELECT FROM webos_files.retired_home h WHERE h.subject=OLD.owner_subject) THEN RETURN OLD; END IF;
    SELECT array_agg(r.route) INTO routes FROM webos_accounting.route r
    WHERE (r.business,r.destination)=(OLD.business,OLD.project)
      AND NOT EXISTS(SELECT FROM webos_accounting.event e WHERE e.route=r.route)
      AND NOT EXISTS(SELECT FROM webos_accounting.source_decision s WHERE s.route=r.route);
    DELETE FROM webos_accounting.account_mapping m WHERE m.route=ANY(routes);
    DELETE FROM webos_accounting.route r WHERE r.route=ANY(routes);
    RETURN OLD;
END;
$$;
REVOKE ALL ON FUNCTION webos_accounting.release_unused_destination_routes() FROM PUBLIC;
CREATE TRIGGER release_unused_accounting_destinations BEFORE DELETE ON webos_teams.project
FOR EACH ROW WHEN (OLD.kind='accounting') EXECUTE FUNCTION webos_accounting.release_unused_destination_routes();

CREATE FUNCTION webos_accounting.purge_unreferenced_editions(who text,file_id uuid,protected bigint[])
RETURNS TABLE(ordinals bigint[],attachments text[],pending boolean)
LANGUAGE plpgsql SET search_path=pg_catalog SET jit=off AS $$
DECLARE editions bigint[]; books bigint[];
BEGIN
    SELECT array_agg(r.ordinal ORDER BY r.ordinal),array_agg(s.snapshot)
    INTO ordinals,editions
    FROM webos_files.revision r LEFT JOIN webos_accounting.snapshot s
      ON (s.owner_subject,s.item,s.ordinal)=(r.subject,r.id,r.ordinal)
    WHERE (r.subject,r.id)=(who,file_id) AND NOT r.ordinal=ANY(protected);
    pending:=false;
    IF ordinals IS NULL THEN RETURN NEXT; RETURN; END IF;
    SELECT array_agg(b.book) INTO books FROM webos_accounting.book b WHERE b.snapshot=ANY(editions);

    WITH removed AS (
        DELETE FROM webos_accounting.attachment a WHERE a.book=ANY(books) RETURNING a.digest
    ) SELECT array_agg(DISTINCT digest) INTO attachments FROM removed;
    DELETE FROM webos_accounting.statement_amount WHERE book=ANY(books);
    DELETE FROM webos_accounting.statement_selection WHERE book=ANY(books);
    DELETE FROM webos_accounting.bank_statement WHERE book=ANY(books);
    DELETE FROM webos_accounting.journal_line WHERE book=ANY(books);
    DELETE FROM webos_accounting.record WHERE book=ANY(books);
    DELETE FROM webos_accounting.book WHERE book=ANY(books);
    DELETE FROM webos_accounting.snapshot WHERE snapshot=ANY(editions);
    RETURN NEXT;
END;
$$;

CREATE FUNCTION webos_accounting.purge_private_project(who text,file_id uuid) RETURNS text[]
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF EXISTS(SELECT FROM webos_accounting.receipt_editions d WHERE (d.subject,d.item)=(who,file_id)) THEN
        RAISE EXCEPTION 'Accepted Accounting evidence must be retained' USING ERRCODE='23503';
    END IF;
    RETURN (SELECT r.attachments FROM webos_accounting.purge_unreferenced_editions(who,file_id,'{}') r);
END;
$$;
REVOKE ALL ON FUNCTION webos_accounting.purge_private_project(text,uuid),
    webos_accounting.purge_unreferenced_editions(text,uuid,bigint[]) FROM PUBLIC;
INSERT INTO webos_files.private_project_cleanup(app,function_schema,function_name,edition_function,receipt_editions,capture_full_project)
VALUES('accounting','webos_accounting','purge_private_project','purge_unreferenced_editions','webos_accounting.receipt_editions',false);

COMMIT;
