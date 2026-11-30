BEGIN;

-- A book is one location in one accepted Files revision. Its account and
-- statement identifiers can also occur in other locations and other files.
CREATE TABLE webos_accounting.bank_statement (
    book bigint, id text, account text NOT NULL, statement_day date NOT NULL,
    status text NOT NULL CHECK (status IN ('draft','done')),
    ending_units bigint NOT NULL, opening_units bigint, adjustment text,
    has_amounts boolean NOT NULL,
    collection text GENERATED ALWAYS AS ('recons') STORED,
    chart text GENERATED ALWAYS AS ('accounts') STORED,
    PRIMARY KEY (book,id),
    FOREIGN KEY (book,collection,id) REFERENCES webos_accounting.record,
    FOREIGN KEY (book,chart,account) REFERENCES webos_accounting.record,
    CHECK (status='draft' OR (has_amounts AND opening_units IS NOT NULL))
);
CREATE UNIQUE INDEX bank_statement_closed_day ON webos_accounting.bank_statement (book,account,statement_day) WHERE status='done';
CREATE UNIQUE INDEX bank_statement_draft ON webos_accounting.bank_statement (book,account) WHERE status='draft';

-- Draft picks are suggestions. Completed picks identify the transaction as it
-- appeared at close. A discrepancy report can compare them to a later book
-- in which the transaction has been edited or is missing.
CREATE TABLE webos_accounting.statement_selection (
    book bigint, statement text, txn text CHECK (txn<>''), position integer NOT NULL CHECK (position>0),
    PRIMARY KEY (book,statement,txn), UNIQUE (book,statement,position),
    FOREIGN KEY (book,statement) REFERENCES webos_accounting.bank_statement
);
CREATE TABLE webos_accounting.statement_amount (
    book bigint, statement text, txn text CHECK (txn<>''), units bigint NOT NULL,
    PRIMARY KEY (book,statement,txn),
    FOREIGN KEY (book,statement) REFERENCES webos_accounting.bank_statement
);
ALTER TABLE webos_accounting.bank_statement ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.statement_selection ENABLE ROW LEVEL SECURITY;
ALTER TABLE webos_accounting.statement_amount ENABLE ROW LEVEL SECURITY;

-- The current Accounting wire format uses exact JavaScript-safe integer
-- hundredths. PostgreSQL never rounds a submitted fractional money value.
CREATE FUNCTION webos_accounting.statement_units(v jsonb) RETURNS bigint
LANGUAGE plpgsql IMMUTABLE STRICT SET search_path=pg_catalog AS $$
DECLARE n numeric;
BEGIN
    IF jsonb_typeof(v)='number' THEN
        n:=(v #>> '{}')::numeric;
        IF n=trunc(n) AND abs(n)<=9007199254740991 THEN RETURN n::bigint; END IF;
    END IF;
    RAISE EXCEPTION 'Expected exact integer Accounting statement units' USING ERRCODE='22023';
END;
$$;

CREATE FUNCTION webos_accounting.import_statements(b bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM webos_accounting.record WHERE book=b AND collection='recons') THEN RETURN; END IF;
    IF EXISTS (
        SELECT FROM webos_accounting.record r WHERE r.book=b AND collection='recons' AND
        (jsonb_typeof(fields->'clearedIds') IS DISTINCT FROM 'array'
         OR jsonb_typeof(fields->'accountId') IS DISTINCT FROM 'string'
         OR coalesce(fields->>'statementDate','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
         OR to_char((fields->>'statementDate')::date,'YYYY-MM-DD')<>fields->>'statementDate'
         OR jsonb_typeof(fields->'amounts') NOT IN ('null','object')
         OR jsonb_typeof(fields->'adjustmentId') NOT IN ('null','string')))
    THEN RAISE EXCEPTION 'Invalid Accounting statement fields' USING ERRCODE='22023'; END IF;

    INSERT INTO webos_accounting.bank_statement(book,id,account,statement_day,status,ending_units,opening_units,adjustment,has_amounts)
        SELECT b,id,fields->>'accountId',(fields->>'statementDate')::date,fields->>'status',
               webos_accounting.statement_units(fields->'endingBalance'),
               webos_accounting.statement_units(nullif(fields->'beginningBalance','null')),fields->>'adjustmentId',
               coalesce(jsonb_typeof(fields->'amounts')='object',false)
          FROM webos_accounting.record WHERE book=b AND collection='recons';
    IF EXISTS (SELECT FROM webos_accounting.bank_statement s JOIN webos_accounting.record a
        ON (a.book,a.collection,a.id)=(s.book,'accounts',s.account)
        WHERE s.book=b AND coalesce(a.fields->>'type','') NOT IN ('bank','creditCard')) THEN
        RAISE EXCEPTION 'Choose a bank or credit card account' USING ERRCODE='22023';
    END IF;
    INSERT INTO webos_accounting.statement_selection
        SELECT b,id,CASE WHEN jsonb_typeof(x.v)='string' THEN x.v#>>'{}' END,x.n
          FROM webos_accounting.record r CROSS JOIN LATERAL jsonb_array_elements(r.fields->'clearedIds') WITH ORDINALITY x(v,n)
         WHERE r.book=b AND r.collection='recons';
    INSERT INTO webos_accounting.statement_amount
        SELECT b,id,x.key,webos_accounting.statement_units(x.value)
          FROM webos_accounting.record r CROSS JOIN LATERAL jsonb_each(nullif(r.fields->'amounts','null')) x
         WHERE r.book=b AND r.collection='recons';

    IF EXISTS (SELECT FROM webos_accounting.bank_statement s
        JOIN webos_accounting.statement_selection p ON (p.book,p.statement)=(s.book,s.id)
        WHERE s.book=b AND s.status='done' GROUP BY s.account,p.txn HAVING count(*)>1) THEN
        RAISE EXCEPTION 'Accounting transaction cleared twice on one account' USING ERRCODE='22023';
    END IF;
    IF EXISTS (
        SELECT FROM webos_accounting.statement_selection p FULL JOIN webos_accounting.statement_amount a USING(book,statement,txn)
        JOIN webos_accounting.bank_statement s ON (s.book,s.id)=(coalesce(p.book,a.book),coalesce(p.statement,a.statement))
        WHERE s.book=b AND s.status='done' AND (p.txn IS NULL OR a.txn IS NULL OR a.units=0))
       OR EXISTS (SELECT FROM webos_accounting.bank_statement s WHERE s.book=b AND s.status='done'
         AND s.adjustment IS NOT NULL AND NOT EXISTS (SELECT FROM webos_accounting.statement_selection p
             WHERE (p.book,p.statement,p.txn)=(b,s.id,s.adjustment))) THEN
        RAISE EXCEPTION 'Invalid frozen amounts or adjustment for the selected transactions' USING ERRCODE='22023';
    END IF;
    IF EXISTS (
        WITH balances AS (
            SELECT s.*, lag(ending_units,1,0::bigint) OVER (PARTITION BY s.account ORDER BY statement_day) AS previous,
                   CASE a.fields->>'type' WHEN 'creditCard' THEN -1 ELSE 1 END AS sign,
                   coalesce((SELECT sum(m.units) FROM webos_accounting.statement_amount m
                             WHERE (m.book,m.statement)=(s.book,s.id)),0) AS movement
              FROM webos_accounting.bank_statement s JOIN webos_accounting.record a
                ON (a.book,a.collection,a.id)=(s.book,'accounts',s.account)
             WHERE s.book=b AND s.status='done')
        SELECT FROM balances WHERE opening_units<>previous OR abs(movement)>9007199254740991
            OR ending_units<>previous+sign*movement) THEN
        RAISE EXCEPTION 'Accounting statement does not balance with the preceding close' USING ERRCODE='22023';
    END IF;

    -- Keep extension metadata and the distinction between absent and explicit
    -- null optional fields. No ordered selections or monetary maps remain here.
    UPDATE webos_accounting.record SET fields=fields-ARRAY['accountId','statementDate','status','endingBalance',
        'beginningBalance','adjustmentId','clearedIds','amounts'] ||
        (SELECT coalesce(jsonb_object_agg(k,fields->k),'{}') FROM unnest(ARRAY['beginningBalance','adjustmentId','amounts']) k
          WHERE fields->k='null'::jsonb)
      WHERE book=b AND collection='recons';
END;
$$;

ALTER FUNCTION webos_accounting.project_book(webos_accounting.book) RENAME TO project_book_records;
CREATE FUNCTION webos_accounting.project_book(b webos_accounting.book) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT jsonb_set(webos_accounting.project_book_records(b),'{backup,collections,recons}',coalesce((
        SELECT jsonb_agg(r.fields || jsonb_build_object('id',s.id,'accountId',s.account,'status',s.status,
               'statementDate',to_char(s.statement_day,'YYYY-MM-DD'),'endingBalance',s.ending_units,
               'clearedIds',coalesce((SELECT jsonb_agg(p.txn ORDER BY p.position) FROM webos_accounting.statement_selection p
                                      WHERE (p.book,p.statement)=(s.book,s.id)),'[]')) ||
               jsonb_strip_nulls(jsonb_build_object('beginningBalance',s.opening_units,'adjustmentId',s.adjustment)) ||
               CASE WHEN s.has_amounts THEN jsonb_build_object('amounts',coalesce((
                   SELECT jsonb_object_agg(a.txn,a.units) FROM webos_accounting.statement_amount a
                   WHERE (a.book,a.statement)=(s.book,s.id)),'{}')) ELSE '{}'::jsonb END ORDER BY r.position)
          FROM webos_accounting.bank_statement s JOIN webos_accounting.record r
            ON (r.book,r.collection,r.id)=(s.book,'recons',s.id) WHERE s.book=b.book),'[]'));
$$;

ALTER FUNCTION webos_accounting.import_book(bigint,integer,jsonb,jsonb,jsonb) RENAME TO import_book_records;
CREATE FUNCTION webos_accounting.import_book(s bigint,pos integer,profile jsonb,wrapper jsonb,doc jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE b bigint;
BEGIN
    PERFORM webos_accounting.import_book_records(s,pos,profile,wrapper,doc);
    SELECT book INTO STRICT b FROM webos_accounting.book WHERE snapshot=s AND position=pos;
    PERFORM webos_accounting.import_statements(b);
END;
$$;
REVOKE ALL ON FUNCTION webos_accounting.statement_units(jsonb),webos_accounting.import_statements(bigint),
    webos_accounting.project_book(webos_accounting.book),webos_accounting.import_book(bigint,integer,jsonb,jsonb,jsonb) FROM PUBLIC;

DO $$
DECLARE b bigint;
BEGIN
    FOR b IN SELECT DISTINCT book FROM webos_accounting.record WHERE collection='recons' LOOP
        PERFORM webos_accounting.import_statements(b);
    END LOOP;
    IF EXISTS (SELECT FROM webos_accounting.snapshot s JOIN webos_files.revision v
        ON (v.subject,v.id,v.ordinal)=(s.owner_subject,s.item,s.ordinal) JOIN webos_files.content c USING(digest)
        WHERE webos_accounting.export_snapshot(s.snapshot) IS DISTINCT FROM convert_from(c.bytes,'UTF8')::jsonb) THEN
        RAISE EXCEPTION 'Historical Accounting project did not reconstruct';
    END IF;
END;
$$;
COMMIT;
