BEGIN;
-- Retry scheduling belongs to the individual event, independent of its immutable decision and receipt.
CREATE TABLE webos_accounting.retry (
    event uuid PRIMARY KEY REFERENCES webos_accounting.event,
    reason text NOT NULL, retry_after timestamptz NOT NULL
);
ALTER TABLE webos_accounting.retry ENABLE ROW LEVEL SECURITY;

-- Called using the same registered principal as the Files request. One invocation commits at most one journal.
-- A null result means that this owner has no outstanding work. Otherwise the result is seconds until more work.
CREATE FUNCTION webos_accounting.advance() RETURNS double precision
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_files.actor_for('read'); selected record; reason text;
BEGIN
    IF NOT webos_files.preview_available('accounting') THEN RETURN NULL; END IF;
    SELECT r.business,e.event,delay.retry_after INTO selected
      FROM webos_accounting.route r JOIN webos_accounting.event e USING(route)
      JOIN webos_teams.project p ON (p.business,p.project)=(r.business,r.destination)
      JOIN webos_teams.member m ON (m.business,m.subject,m.role)=(r.business,p.owner_subject,'manager')
      JOIN webos_teams.enrolled enabled ON enabled.subject=m.subject
      LEFT JOIN webos_accounting.retry delay USING(event)
      WHERE p.owner_subject=who AND NOT EXISTS(SELECT FROM webos_accounting.delivery receipt WHERE receipt.event=e.event)
        AND (e.reverses IS NULL OR EXISTS(SELECT FROM webos_accounting.delivery orig WHERE orig.event=e.reverses))
      ORDER BY delay.retry_after NULLS FIRST,e.ordinal,e.day,e.event LIMIT 1;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF selected.retry_after>clock_timestamp() THEN
        RETURN greatest(0,extract(epoch FROM selected.retry_after-clock_timestamp()));
    END IF;
    BEGIN
        PERFORM webos_accounting.deliver(selected.business,selected.event);
        DELETE FROM webos_accounting.retry WHERE event=selected.event;
    EXCEPTION WHEN SQLSTATE 'WF409' OR SQLSTATE 'WF404' OR SQLSTATE '22023' OR SQLSTATE '53100' THEN
        GET STACKED DIAGNOSTICS reason=MESSAGE_TEXT;
        INSERT INTO webos_accounting.retry VALUES(selected.event,reason,clock_timestamp()+interval '15 seconds')
          ON CONFLICT(event) DO UPDATE SET reason=excluded.reason,retry_after=excluded.retry_after;
    END;
    RETURN 0;
END;
$$;

CREATE FUNCTION webos_accounting.route_status(team uuid,source_names text[]) RETURNS TABLE(
    source_book text,destination_book text,posted bigint,pending bigint,issue text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_teams.manager(team); f record;
BEGIN
    IF NOT webos_files.preview_available('accounting') THEN RAISE EXCEPTION 'Accounting preview unavailable' USING ERRCODE='42501'; END IF;
    SELECT * INTO STRICT f FROM webos_files.file_info(source_names);
    RETURN QUERY SELECT r.source_book,r.destination_book,count(d.event),
        count(e.event)-count(d.event),(array_agg(delay.reason ORDER BY e.ordinal,e.event)
        FILTER(WHERE delay.reason IS NOT NULL AND d.event IS NULL))[1]
      FROM webos_teams.project p JOIN webos_accounting.route r ON (r.business,r.source_project)=(p.business,p.project)
      LEFT JOIN webos_accounting.event e USING(route) LEFT JOIN webos_accounting.delivery d USING(event)
      LEFT JOIN webos_accounting.retry delay USING(event)
      WHERE (p.business,p.owner_subject,p.item)=(team,who,f.id)
      GROUP BY r.route,r.source_book,r.destination_book ORDER BY r.source_book;
END;
$$;
REVOKE ALL ON FUNCTION webos_accounting.advance(),webos_accounting.route_status(uuid,text[]) FROM PUBLIC;
COMMIT;
