BEGIN;
-- The signed editor only performs a local undo for a private, unbound book.
-- Returning a receipt after a lost response still requires the original file
-- identity, but the accepted revision can already have advanced.
CREATE FUNCTION webos_accounting.statement_bound(names text[],expected text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_files.actor_for('read'); f record; bound boolean;
BEGIN
    IF NOT webos_files.preview_available('accounting') THEN RAISE EXCEPTION 'Accounting preview unavailable' USING ERRCODE='42501'; END IF;
    PERFORM pg_advisory_xact_lock(4831,0);
    SELECT * INTO STRICT f FROM webos_files.file_info(names);
    IF split_part(expected,'.',1) IS DISTINCT FROM f.id::text THEN RAISE EXCEPTION 'Accounting file changed' USING ERRCODE='WF409'; END IF;
    SELECT EXISTS(SELECT FROM webos_teams.project WHERE (owner_subject,item,kind)=(who,f.id,'accounting')) INTO bound;
    IF NOT bound AND expected IS DISTINCT FROM f.id::text||'.'||f.ordinal THEN
        RAISE EXCEPTION 'Private Accounting file changed' USING ERRCODE='WF409';
    END IF;
    RETURN bound;
END;
$$;
REVOKE ALL ON FUNCTION webos_accounting.statement_bound(text[],text) FROM PUBLIC;
COMMIT;
