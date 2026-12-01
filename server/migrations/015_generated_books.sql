BEGIN;

-- A generated write reconstructs the complete project before the Files
-- edition is inserted. Keep the FK and check it at transaction commit.
ALTER TABLE webos_accounting.snapshot ALTER CONSTRAINT snapshot_owner_subject_item_ordinal_fkey
    DEFERRABLE INITIALLY DEFERRED;

CREATE FUNCTION webos_accounting.import_document(who text,target uuid,edition bigint,doc jsonb) RETURNS bigint
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE s bigint; extra record;
BEGIN
    IF (doc->'app',doc->'version',jsonb_typeof(doc->'projectId')) IS DISTINCT FROM ('"accounting"'::jsonb,'1'::jsonb,'string')
       OR length(doc->>'projectId') NOT BETWEEN 1 AND 128 THEN RAISE EXCEPTION 'Expected Accounting project' USING ERRCODE='22023'; END IF;
    INSERT INTO webos_accounting.snapshot(owner_subject,item,ordinal,native_id,has_books) VALUES(who,target,edition,doc->>'projectId',doc ? 'books')
      RETURNING snapshot INTO s;
    PERFORM webos_accounting.import_book(s,1,doc->'location','{}',doc-ARRAY['books','location','projectId']);
    FOR extra IN SELECT v,n FROM jsonb_array_elements(doc->'books') WITH ORDINALITY x(v,n) LOOP
        PERFORM webos_accounting.import_book(s,extra.n::integer+1,extra.v->'profile',extra.v-ARRAY['profile','document'],extra.v->'document');
    END LOOP;
    IF webos_accounting.export_snapshot(s) IS DISTINCT FROM doc THEN
        RAISE EXCEPTION 'Accounting records do not reconstruct the submitted project' USING ERRCODE='22023';
    END IF;
    RETURN s;
EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN
    RAISE EXCEPTION 'Invalid Accounting project: %',SQLERRM USING ERRCODE='22023';
END;
$$;

CREATE OR REPLACE FUNCTION webos_accounting.import_revision(who text,target uuid,edition bigint) RETURNS bigint
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE raw text:=convert_from(webos_files.revision_bytes(who,target,edition),'UTF8');
BEGIN
    IF NOT (raw IS JSON OBJECT WITH UNIQUE KEYS) THEN RAISE EXCEPTION 'Invalid Accounting JSON' USING ERRCODE='22023'; END IF;
    RETURN webos_accounting.import_document(who,target,edition,raw::jsonb);
EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN
    RAISE EXCEPTION 'Invalid Accounting project: %',SQLERRM USING ERRCODE='22023';
END;
$$;

CREATE FUNCTION webos_accounting.write_native(who text,target uuid,edition bigint,doc jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF EXISTS(SELECT FROM webos_accounting.snapshot s WHERE (s.owner_subject,s.item,s.ordinal)=(who,target,edition-1)
          AND s.native_id IS DISTINCT FROM doc->>'projectId') THEN
        RAISE EXCEPTION 'The accepted Accounting project identity cannot change' USING ERRCODE='22023';
    END IF;
    PERFORM webos_accounting.import_document(who,target,edition,doc);
END;
$$;

CREATE FUNCTION webos_accounting.read_native(who text,target uuid,edition bigint) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT webos_accounting.export_snapshot(s.snapshot) FROM webos_accounting.snapshot s
        WHERE (s.owner_subject,s.item,s.ordinal)=(who,target,edition)
$$;

CREATE OR REPLACE FUNCTION webos_accounting.capture_revision() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
    IF NEW.codec IS NULL AND EXISTS(SELECT FROM webos_teams.project
        WHERE (owner_subject,item,kind)=(NEW.subject,NEW.id,'accounting')) THEN
        PERFORM webos_accounting.import_revision(NEW.subject,NEW.id,NEW.ordinal);
    END IF;
    RETURN NEW;
END;
$$;

INSERT INTO webos_files.project_codec VALUES('accounting/1-json-1','accounting','webos_accounting','write_native','read_native');
INSERT INTO webos_files.project_extension VALUES('.accountingbook','accounting/1-json-1');
REVOKE ALL ON FUNCTION webos_accounting.import_document(text,uuid,bigint,jsonb),
    webos_accounting.write_native(text,uuid,bigint,jsonb),webos_accounting.read_native(text,uuid,bigint) FROM PUBLIC;
COMMIT;
