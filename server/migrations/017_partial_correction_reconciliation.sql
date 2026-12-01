BEGIN;

-- A partial refund is its own journal. Its source journal is a prerequisite,
-- and the same completed-statement boundary applies as for a full reversal.
-- Ordinary prerequisites, such as issuing an invoice before collection,
-- keep their existing delivery behavior.
ALTER TABLE webos_accounting.prerequisite ADD COLUMN guard_reconciliation boolean NOT NULL DEFAULT false;

CREATE FUNCTION webos_accounting.correction_window_open(book_id bigint, correction_day date, original uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT NOT EXISTS(
        SELECT FROM webos_accounting.bank_statement s
        JOIN webos_accounting.statement_selection selected ON (selected.book,selected.statement)=(s.book,s.id)
        WHERE s.book=book_id AND s.status='done' AND s.statement_day>=correction_day
          AND selected.txn='webos-'||original)
$$;
REVOKE ALL ON FUNCTION webos_accounting.correction_window_open(bigint,date,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION webos_accounting.deliver(team uuid, wanted uuid) RETURNS text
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
    IF NOT webos_accounting.correction_window_open(b.book,e.day,e.reverses) OR EXISTS(
        SELECT FROM webos_accounting.prerequisite dependency WHERE dependency.event=wanted AND dependency.guard_reconciliation
          AND NOT webos_accounting.correction_window_open(b.book,e.day,dependency.required)) THEN
        RAISE EXCEPTION 'Correction requires an open reconciliation date' USING ERRCODE='WF409';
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

COMMIT;
