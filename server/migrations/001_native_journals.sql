BEGIN;
CREATE SCHEMA webos_accounting;
CREATE TABLE webos_accounting.snapshot (
    snapshot bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, owner_subject text NOT NULL,
    item uuid NOT NULL, ordinal bigint NOT NULL, native_id text NOT NULL, has_books boolean NOT NULL,
    UNIQUE(owner_subject,item,ordinal), FOREIGN KEY(owner_subject,item,ordinal) REFERENCES webos_files.revision
);
CREATE TABLE webos_accounting.book (
    book bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, snapshot bigint NOT NULL REFERENCES webos_accounting.snapshot,
    position integer NOT NULL CHECK(position>0), profile jsonb, wrapper jsonb NOT NULL, document_header jsonb NOT NULL,
    backup_header jsonb NOT NULL, has_files boolean NOT NULL,
    local_id text GENERATED ALWAYS AS (coalesce(profile->>'id','@primary')) STORED,
    UNIQUE(snapshot,position), UNIQUE(snapshot,local_id)
);
CREATE UNIQUE INDEX accounting_book_name ON webos_accounting.book(snapshot,lower(profile->>'name'));
CREATE TABLE webos_accounting.record (
    book bigint REFERENCES webos_accounting.book, collection text, id text CHECK(length(id)>0 AND strpos(id,':')=0),
    position integer NOT NULL CHECK(position>0), fields jsonb NOT NULL,
    PRIMARY KEY(book,collection,id), UNIQUE(book,collection,position)
);
CREATE TABLE webos_accounting.journal_line (
    book bigint, txn text, position integer CHECK(position>0),
    txn_collection text GENERATED ALWAYS AS ('txns') STORED,
    chart_collection text GENERATED ALWAYS AS ('accounts') STORED,
    account text NOT NULL, debit bigint CHECK(debit BETWEEN 0 AND 9007199254740991),
    credit bigint CHECK(credit BETWEEN 0 AND 9007199254740991), fields jsonb NOT NULL,
    PRIMARY KEY(book,txn,position), FOREIGN KEY(book,txn_collection,txn) REFERENCES webos_accounting.record,
    FOREIGN KEY(book,chart_collection,account) REFERENCES webos_accounting.record,
    CHECK (coalesce(debit,0)=0 OR coalesce(credit,0)=0)
);
CREATE TABLE webos_accounting.attachment (
    book bigint, txn text, position integer CHECK(position>0), name text NOT NULL,
    txn_collection text GENERATED ALWAYS AS ('txns') STORED, digest text NOT NULL REFERENCES webos_files.content,
    fields jsonb NOT NULL, PRIMARY KEY(book,txn,position), UNIQUE(book,txn,name),
    FOREIGN KEY(book,txn_collection,txn) REFERENCES webos_accounting.record
);
ALTER TABLE webos_accounting.snapshot ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.book ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.record ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.journal_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.attachment ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION webos_accounting.collections() RETURNS text[]
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
    SELECT ARRAY['accounts','contacts','items','txns','bankLines','rules','recurring','taxRates','recons'];
$$;

-- Rebuild every stored collection and its order. Attachment bytes come from the Files content store.
CREATE FUNCTION webos_accounting.project_book(b webos_accounting.book) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    WITH records AS (
        SELECT r.collection,r.position,r.fields||jsonb_build_object('id',r.id)||
        CASE WHEN r.collection='txns' AND r.fields->>'type'='journal' THEN jsonb_build_object('lines',
            (SELECT coalesce(jsonb_agg(l.fields||jsonb_build_object('accountId',l.account)||
               jsonb_strip_nulls(jsonb_build_object('debit',l.debit,'credit',l.credit)) ORDER BY l.position),'[]')
             FROM webos_accounting.journal_line l WHERE (l.book,l.txn)=(b.book,r.id))) ELSE '{}'::jsonb END||
        CASE WHEN r.collection='txns' AND r.fields ? 'attachments' THEN jsonb_build_object('attachments',
            (SELECT coalesce(jsonb_agg(a.fields||jsonb_build_object('name',a.name,'path','attachments/'||a.txn||'/'||a.name,
                'size',octet_length(c.bytes)) ORDER BY a.position),'[]')
             FROM webos_accounting.attachment a JOIN webos_files.content c USING(digest)
             WHERE (a.book,a.txn)=(b.book,r.id))) ELSE '{}'::jsonb END AS data
        FROM webos_accounting.record r WHERE r.book=b.book
    ) SELECT b.document_header||jsonb_build_object('backup',b.backup_header||jsonb_build_object('collections',
       (SELECT jsonb_object_agg(k,coalesce((SELECT jsonb_agg(data ORDER BY position) FROM records WHERE collection=k),'[]'))
        FROM unnest(webos_accounting.collections()) k)))||
       CASE WHEN b.has_files THEN jsonb_build_object('files',coalesce((SELECT jsonb_object_agg('attachments/'||a.txn||'/'||a.name,
           replace(encode(c.bytes,'base64'),chr(10),'')) FROM webos_accounting.attachment a JOIN webos_files.content c USING(digest)
           WHERE a.book=b.book),'{}')) ELSE '{}'::jsonb END;
$$;
CREATE FUNCTION webos_accounting.export_snapshot(s bigint) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT webos_accounting.project_book(b)||jsonb_build_object('projectId',n.native_id)||
      CASE WHEN b.profile IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('location',b.profile) END||
      CASE WHEN n.has_books THEN jsonb_build_object('books',coalesce((SELECT jsonb_agg(k.wrapper||jsonb_build_object(
          'profile',k.profile,'document',webos_accounting.project_book(k)) ORDER BY k.position)
          FROM webos_accounting.book k WHERE k.snapshot=s AND k.position>1),'[]')) ELSE '{}'::jsonb END
    FROM webos_accounting.snapshot n JOIN webos_accounting.book b USING(snapshot) WHERE n.snapshot=s AND b.position=1;
$$;

CREATE FUNCTION webos_accounting.import_book(s bigint,pos integer,profile jsonb,wrapper jsonb,doc jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE backup jsonb:=doc->'backup'; col jsonb:=backup->'collections'; b bigint; att record; payload bytea;
BEGIN
    IF (backup->'format',backup->'version',jsonb_typeof(backup->'settings'),jsonb_typeof(col)) IS DISTINCT FROM
      ('"puter-bookkeeping-backup"'::jsonb,'1'::jsonb,'object','object')
      OR coalesce(backup#>>'{settings,currency}','USD') !~ '^[A-Z]{3}$'
      OR EXISTS(SELECT FROM unnest(webos_accounting.collections()) k WHERE jsonb_typeof(col->k) IS DISTINCT FROM 'array')
      OR (pos>1 AND (profile IS NULL OR doc ?| ARRAY['books','location']))
      OR (profile IS NULL AND backup#>>'{settings,timeZone}' IS NOT NULL)
      OR (profile IS NOT NULL AND (coalesce(profile->>'id','') !~ '^[A-Za-z0-9_-]{1,64}$'
          OR length(btrim(coalesce(profile->>'name',''))) NOT BETWEEN 1 AND 80 OR btrim(profile->>'name')<>profile->>'name'
          OR profile->'timeZone' IS DISTINCT FROM backup#>'{settings,timeZone}'
          OR NOT EXISTS(SELECT FROM pg_timezone_names z WHERE z.name=profile->>'timeZone')))
    THEN RAISE EXCEPTION 'Invalid accounting book' USING ERRCODE='22023'; END IF;
    INSERT INTO webos_accounting.book(snapshot,position,profile,wrapper,document_header,backup_header,has_files)
      VALUES(s,pos,profile,wrapper,doc-ARRAY['backup','files'],backup-'collections',doc ? 'files') RETURNING book INTO b;
    INSERT INTO webos_accounting.record(book,collection,id,position,fields)
      SELECT b,c.key,r.v->>'id',r.n,r.v-'id'-
        (CASE WHEN c.key='txns' AND r.v->>'type'='journal' THEN ARRAY['lines'] ELSE ARRAY[]::text[] END)||
        CASE WHEN c.key='txns' AND r.v ? 'attachments' THEN '{"attachments":null}'::jsonb ELSE '{}'::jsonb END
      FROM jsonb_each(col) c CROSS JOIN LATERAL jsonb_array_elements(c.value) WITH ORDINALITY r(v,n);
    IF EXISTS(SELECT FROM jsonb_array_elements(col->'txns') t WHERE jsonb_typeof(t->'date') IS DISTINCT FROM 'string'
        OR t->>'date' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR (t->>'date')::date::text<>t->>'date'
        OR NOT (coalesce(t->>'type','')=ANY(ARRAY['invoice','payment','estimate','salesReceipt','creditMemo','refundReceipt',
             'expense','check','bill','billPayment','vendorCredit','ccCredit','purchaseOrder','deposit','transfer','journal','ccPayment'])))
    THEN RAISE EXCEPTION 'Invalid accounting transaction' USING ERRCODE='22023'; END IF;
    INSERT INTO webos_accounting.journal_line(book,txn,position,account,debit,credit,fields)
      SELECT b,t->>'id',l.n,l.v->>'accountId',(l.v->>'debit')::bigint,(l.v->>'credit')::bigint,
             l.v-ARRAY['accountId','debit','credit'] FROM jsonb_array_elements(col->'txns') t
        CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN t->>'type'='journal' THEN t->'lines' ELSE '[]' END) WITH ORDINALITY l(v,n);
    IF EXISTS(SELECT FROM webos_accounting.record r WHERE r.book=b AND r.collection='txns' AND r.fields->>'type'='journal'
       AND NOT coalesce((r.fields->>'voided')::boolean,false) AND NOT EXISTS(SELECT FROM webos_accounting.journal_line l
        WHERE (l.book,l.txn)=(r.book,r.id) GROUP BY l.txn HAVING sum(coalesce(l.debit,0))=sum(coalesce(l.credit,0))
          AND count(*) FILTER(WHERE coalesce(l.debit,0)+coalesce(l.credit,0)>0)>=2))
    THEN RAISE EXCEPTION 'Unbalanced accounting journal' USING ERRCODE='22023'; END IF;
    FOR att IN SELECT t->>'id' AS txn,a.v,a.n FROM jsonb_array_elements(col->'txns') t
            CROSS JOIN LATERAL jsonb_array_elements(t->'attachments') WITH ORDINALITY a(v,n) LOOP
        IF coalesce(att.v->>'name','') IN ('','.','..') OR att.v->>'name' ~ '[/\\]'
           OR att.v->>'path' IS DISTINCT FROM 'attachments/'||att.txn||'/'||(att.v->>'name')
           OR jsonb_typeof(doc->'files'->(att.v->>'path')) IS DISTINCT FROM 'string'
        THEN RAISE EXCEPTION 'Invalid accounting attachment' USING ERRCODE='22023'; END IF;
        payload:=decode(doc->'files'->>(att.v->>'path'),'base64');
        INSERT INTO webos_files.content(bytes) VALUES(payload) ON CONFLICT(digest) DO NOTHING;
        INSERT INTO webos_accounting.attachment(book,txn,position,name,digest,fields) VALUES(b,att.txn,att.n,att.v->>'name',
           encode(sha256(payload),'hex'),att.v-ARRAY['name','path','size']);
    END LOOP;
END;
$$;

CREATE FUNCTION webos_accounting.import_revision(who text,target uuid,edition bigint) RETURNS bigint
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE raw text; doc jsonb; s bigint; extra record;
BEGIN
    SELECT convert_from(c.bytes,'UTF8') INTO STRICT raw FROM webos_files.revision r JOIN webos_files.content c USING(digest)
     WHERE (r.subject,r.id,r.ordinal)=(who,target,edition);
    IF NOT (raw IS JSON OBJECT WITH UNIQUE KEYS) THEN RAISE EXCEPTION 'Invalid Accounting JSON' USING ERRCODE='22023'; END IF;
    doc:=raw::jsonb;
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

-- Only explicitly bound team files become relational Accounting destinations.
CREATE FUNCTION webos_accounting.bind_book(team uuid,names text[],revision text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_teams.manager(team); p uuid; f record;
BEGIN
    IF NOT webos_files.preview_available('accounting') THEN RAISE EXCEPTION 'Accounting preview unavailable' USING ERRCODE='42501'; END IF;
    IF lower(names[cardinality(names)]) NOT LIKE '%.accountingbook' THEN RAISE EXCEPTION 'Expected Accounting file' USING ERRCODE='22023'; END IF;
    p:=webos_teams.bind_project(team,names,revision,'accounting');
    SELECT * INTO STRICT f FROM webos_files.file_info(names);
    IF NOT EXISTS(SELECT FROM webos_accounting.snapshot WHERE (owner_subject,item,ordinal)=(who,f.id,f.ordinal)) THEN
        PERFORM webos_accounting.import_revision(who,f.id,f.ordinal);
    END IF;
    INSERT INTO webos_files.versioned_item VALUES(who,f.id) ON CONFLICT DO NOTHING;
    RETURN p;
END;
$$;
CREATE FUNCTION webos_accounting.capture_revision() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
    IF EXISTS(SELECT FROM webos_teams.project WHERE (owner_subject,item,kind)=(NEW.subject,NEW.id,'accounting')) THEN
        PERFORM webos_accounting.import_revision(NEW.subject,NEW.id,NEW.ordinal);
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER accounting_native_revision AFTER INSERT ON webos_files.revision FOR EACH ROW EXECUTE FUNCTION webos_accounting.capture_revision();
CREATE FUNCTION webos_accounting.open_native(names text[],target uuid,edition bigint) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE who text:=webos_files.actor_for('read'); s bigint; f record;
BEGIN
    SELECT snapshot INTO s FROM webos_accounting.snapshot WHERE (owner_subject,item,ordinal)=(who,target,edition);
    IF s IS NULL THEN RETURN NULL; END IF;
    SELECT * INTO STRICT f FROM webos_files.file_info(names);
    IF (f.id,f.ordinal) IS DISTINCT FROM (target,edition) THEN RAISE EXCEPTION 'Accounting project changed' USING ERRCODE='WF409'; END IF;
    RETURN webos_accounting.export_snapshot(s)::text;
END;
$$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA webos_accounting FROM PUBLIC;
COMMIT;
