BEGIN;

-- Eligibility still precedes delivery. The selected destination must belong
-- to the authenticated account and retain its manager membership.

CREATE OR REPLACE FUNCTION webos_accounting.advance() RETURNS double precision
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_files.actor_for('read'); selected record; reason text;
BEGIN
    IF NOT webos_files.preview_available('accounting') OR NOT webos_teams.available_to(who) THEN RETURN NULL; END IF;
    SELECT r.business,e.event,delay.retry_after INTO selected
      FROM webos_accounting.route r JOIN webos_accounting.event e USING(route)
      JOIN webos_teams.project p ON (p.business,p.project)=(r.business,r.destination)
      JOIN webos_teams.member m ON (m.business,m.subject,m.role)=(r.business,p.owner_subject,'manager')
      LEFT JOIN webos_accounting.retry delay USING(event)
      WHERE p.owner_subject=who AND NOT EXISTS(SELECT FROM webos_accounting.delivery receipt WHERE receipt.event=e.event)
        AND webos_accounting.prerequisites_delivered(e.event)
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

COMMIT;
