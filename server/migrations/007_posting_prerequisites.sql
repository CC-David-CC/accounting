BEGIN;
SELECT pg_advisory_xact_lock(4831,0);
ALTER TABLE webos_accounting.route ADD COLUMN purpose text NOT NULL DEFAULT 'rent' CHECK (length(purpose) BETWEEN 1 AND 64);
ALTER TABLE webos_accounting.route DROP CONSTRAINT route_business_source_project_source_book_key,
    ADD UNIQUE(business,source_project,source_book,purpose);

-- A settlement can depend on several bills. Each bill can have multiple settlements.
CREATE TABLE webos_accounting.prerequisite (
    event uuid REFERENCES webos_accounting.event, required uuid REFERENCES webos_accounting.event,
    PRIMARY KEY(event,required), CHECK(event<>required)
);
CREATE INDEX prerequisite_by_required ON webos_accounting.prerequisite(required);
ALTER TABLE webos_accounting.prerequisite ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION webos_accounting.validate_prerequisite() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NOT EXISTS(SELECT FROM webos_accounting.event e JOIN webos_accounting.route r USING(route)
        JOIN webos_accounting.event prior ON prior.event=NEW.required
        JOIN webos_accounting.route p ON p.route=prior.route
        WHERE e.event=NEW.event AND e.day>=prior.day AND (r.business,r.destination,r.destination_book)=(p.business,p.destination,p.destination_book))
        OR EXISTS(SELECT FROM webos_accounting.delivery WHERE event=NEW.event)
        OR EXISTS(WITH RECURSIVE chain(id) AS (
            SELECT NEW.required UNION SELECT p.required FROM webos_accounting.prerequisite p JOIN chain ON p.event=chain.id
        ) SELECT FROM chain WHERE id=NEW.event)
    THEN RAISE EXCEPTION 'Invalid posting prerequisite' USING ERRCODE='23514'; END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER valid_prerequisite BEFORE INSERT OR UPDATE ON webos_accounting.prerequisite
    FOR EACH ROW EXECUTE FUNCTION webos_accounting.validate_prerequisite();

CREATE FUNCTION webos_accounting.prerequisites_delivered(wanted uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT NOT EXISTS(SELECT FROM webos_accounting.prerequisite p
        WHERE p.event=wanted AND NOT EXISTS(SELECT FROM webos_accounting.delivery d WHERE d.event=p.required));
$$;

CREATE FUNCTION webos_accounting.check_delivery_order() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NOT webos_accounting.prerequisites_delivered(NEW.event) THEN
        RAISE EXCEPTION 'An earlier posting is pending' USING ERRCODE='WF409';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER accounting_delivery_order BEFORE INSERT ON webos_accounting.delivery
    FOR EACH ROW EXECUTE FUNCTION webos_accounting.check_delivery_order();

CREATE OR REPLACE FUNCTION webos_accounting.advance() RETURNS double precision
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

CREATE FUNCTION webos_accounting.posting_status(team uuid,source_names text[],family text) RETURNS TABLE(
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
      WHERE (p.business,p.owner_subject,p.item)= (team,who,f.id) AND r.purpose=family
      GROUP BY r.route,r.source_book,r.destination_book ORDER BY r.source_book;
END;
$$;

CREATE OR REPLACE FUNCTION webos_accounting.route_status(team uuid,source_names text[]) RETURNS TABLE(
    source_book text,destination_book text,posted bigint,pending bigint,issue text)
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT * FROM webos_accounting.posting_status(team,source_names,'rent');
$$;
REVOKE ALL ON FUNCTION webos_accounting.validate_prerequisite(),webos_accounting.prerequisites_delivered(uuid),
    webos_accounting.check_delivery_order(),webos_accounting.posting_status(uuid,text[],text) FROM PUBLIC;
COMMIT;
