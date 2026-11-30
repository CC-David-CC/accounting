BEGIN;

-- Exact persisted money on a source line or payment. Quantity and unit price
-- may be fractional, but each extended line has a whole document-unit amount.
CREATE FUNCTION webos_accounting.statement_line(line jsonb) RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
    SELECT CASE WHEN nullif(line->>'qty','') IS NOT NULL AND nullif(line->>'rate','') IS NOT NULL
        THEN round((line->>'qty')::numeric*(line->>'rate')::numeric)
        ELSE coalesce(webos_accounting.statement_units(nullif(line->'amount','null')),0) END;
$$;

-- Net debit on one chart account under the accrual rules used by the
-- reconciliation screen. The same transfer may clear on both accounts.
CREATE FUNCTION webos_accounting.statement_movement(b bigint,tid text,bank text) RETURNS numeric
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE t jsonb; kind text; chart jsonb; line jsonb; side_account text; primary_account text;
        item jsonb; sales boolean; direction integer; subtotal numeric:=0; taxable numeric:=0;
        effect numeric:=0; units numeric; discount numeric:=0; tax numeric:=0; rate numeric;
BEGIN
    SELECT fields INTO t FROM webos_accounting.record WHERE (book,collection,id)=(b,'txns',tid);
    kind:=t->>'type';
    IF t IS NULL OR coalesce((t->>'voided')::boolean,false) OR kind IN ('estimate','purchaseOrder') THEN RETURN 0; END IF;
    IF kind='journal' THEN
        RETURN (SELECT coalesce(sum(coalesce(debit,0)-coalesce(credit,0)),0) FROM webos_accounting.journal_line
                WHERE (book,txn,account)=(b,tid,bank));
    END IF;

    SELECT jsonb_object_agg(role,id) INTO chart FROM (
        SELECT DISTINCT ON (fields->>'role') fields->>'role' AS role,id FROM webos_accounting.record
        WHERE book=b AND collection='accounts' AND nullif(fields->>'role','') IS NOT NULL
        ORDER BY fields->>'role',position) roles;
    IF kind IN ('transfer','payment','billPayment','ccPayment') THEN
        IF kind='transfer' THEN
            primary_account:=t->>'toId'; side_account:=t->>'fromId';
        ELSIF kind='payment' THEN
            primary_account:=coalesce(nullif(t->>'depositToId',''),chart->>'undeposited'); side_account:=chart->>'ar';
        ELSIF kind='billPayment' THEN
            primary_account:=chart->>'ap'; side_account:=t->>'accountId';
        ELSE
            primary_account:=t->>'ccAccountId'; side_account:=t->>'bankAccountId';
        END IF;
        units:=coalesce(webos_accounting.statement_units(t->'amount'),0);
        RETURN CASE WHEN primary_account=bank THEN units ELSE 0 END - CASE WHEN side_account=bank THEN units ELSE 0 END;
    END IF;
    IF kind='deposit' THEN
        FOR line IN SELECT value FROM jsonb_array_elements(t->'lines') LOOP
            units:=coalesce(webos_accounting.statement_units(line->'amount'),0);
            subtotal:=subtotal+units;
            side_account:=CASE WHEN nullif(line->>'paymentId','') IS NOT NULL THEN chart->>'undeposited'
                ELSE coalesce(nullif(line->>'accountId',''),chart->>'uncategorizedIncome') END;
            IF side_account=bank THEN effect:=effect-units; END IF;
        END LOOP;
        units:=coalesce(webos_accounting.statement_units(nullif(t->'cashBack','null')),0);
        IF coalesce(nullif(t->>'cashBackAccountId',''),chart->>'uncategorizedAsset')=bank THEN effect:=effect+units; END IF;
        RETURN effect+CASE WHEN t->>'accountId'=bank THEN subtotal-units ELSE 0 END;
    END IF;

    sales:=kind IN ('invoice','salesReceipt','creditMemo','refundReceipt');
    direction:=CASE WHEN kind IN ('creditMemo','refundReceipt','ccCredit','vendorCredit') THEN -1 ELSE 1 END;
    FOR line IN SELECT value FROM jsonb_array_elements(t->'lines') LOOP
        IF sales AND coalesce(nullif(line->>'kind',''),'item')<>'item' THEN CONTINUE; END IF;
        units:=webos_accounting.statement_line(line);
        subtotal:=subtotal+units;
        IF coalesce((line->>'taxable')::boolean,false) THEN taxable:=taxable+units; END IF;
        side_account:=nullif(line->>'accountId','');
        IF side_account IS NULL AND nullif(line->>'itemId','') IS NOT NULL THEN
            IF line->>'itemId'=line#>>'{itemAccount,itemId}' THEN side_account:=nullif(line#>>'{itemAccount,accountId}',''); END IF;
            IF side_account IS NULL THEN
                SELECT fields INTO item FROM webos_accounting.record WHERE (book,collection,id)=(b,'items',line->>'itemId');
                side_account:=nullif(item->>(CASE WHEN sales THEN 'incomeAccountId' ELSE 'expenseAccountId' END),'');
            END IF;
        END IF;
        side_account:=coalesce(side_account,chart->>(CASE WHEN sales THEN 'sales' ELSE 'uncategorizedExpense' END));
        IF side_account=bank THEN effect:=effect+CASE WHEN sales THEN -units ELSE units END; END IF;
    END LOOP;
    IF sales THEN
        IF t->>'discountType'='pct' THEN discount:=floor(subtotal*coalesce((t->>'discountValue')::numeric,0)/10000+.5);
        ELSIF t->>'discountType'='amt' THEN discount:=coalesce(webos_accounting.statement_units(t->'discountValue'),0); END IF;
        discount:=greatest(0,least(discount,subtotal));
        IF subtotal>0 THEN taxable:=taxable-floor(discount*taxable/subtotal+.5); END IF;
        IF nullif(t->>'taxOverride','') IS NOT NULL THEN tax:=webos_accounting.statement_units(t->'taxOverride');
        ELSIF nullif(t->>'taxRateId','') IS NOT NULL THEN
            rate:=(t->>'taxRateBp')::numeric;
            IF rate IS NULL THEN
                SELECT (fields->>'rate')::numeric INTO rate FROM webos_accounting.record
                 WHERE (book,collection,id)=(b,'taxRates',t->>'taxRateId');
            END IF;
            tax:=floor(taxable*coalesce(rate,0)/10000+.5);
        END IF;
        IF chart->>'discounts'=bank THEN effect:=effect+discount; END IF;
        IF chart->>'salesTax'=bank THEN effect:=effect-tax; END IF;
        primary_account:=CASE kind WHEN 'salesReceipt' THEN coalesce(nullif(t->>'depositToId',''),chart->>'undeposited')
                              WHEN 'refundReceipt' THEN t->>'accountId' ELSE chart->>'ar' END;
        IF primary_account=bank THEN effect:=effect+subtotal-discount+tax; END IF;
    ELSE
        primary_account:=CASE WHEN kind IN ('bill','vendorCredit') THEN chart->>'ap' ELSE t->>'accountId' END;
        IF primary_account=bank THEN effect:=effect-subtotal; END IF;
    END IF;
    RETURN direction*effect;
END;
$$;

CREATE FUNCTION webos_accounting.verify_statement_movements(b bigint) RETURNS void
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
BEGIN
    IF EXISTS (
        SELECT FROM webos_accounting.bank_statement s JOIN webos_accounting.statement_amount a
          ON (a.book,a.statement)=(s.book,s.id) LEFT JOIN webos_accounting.record t
          ON (t.book,t.collection,t.id)=(s.book,'txns',a.txn)
         WHERE s.book=b AND s.status='done' AND (t.id IS NULL OR (t.fields->>'date')::date>s.statement_day
            OR a.units<>webos_accounting.statement_movement(b,a.txn,s.account))) THEN
        RAISE EXCEPTION 'Cleared amount does not match the dated transaction on this account' USING ERRCODE='22023';
    END IF;
END;
$$;

ALTER FUNCTION webos_accounting.import_statements(bigint) RENAME TO import_statement_records;
CREATE FUNCTION webos_accounting.import_statements(b bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE previous_book bigint;
BEGIN
    PERFORM webos_accounting.import_statement_records(b);
    IF NOT EXISTS (SELECT FROM webos_accounting.bank_statement WHERE book=b AND status='done') THEN RETURN; END IF;
    PERFORM webos_accounting.verify_statement_movements(b);
    SELECT prior.book INTO previous_book FROM webos_accounting.book current JOIN webos_accounting.snapshot s USING(snapshot)
      JOIN webos_accounting.snapshot old ON (old.owner_subject,old.item,old.ordinal)=(s.owner_subject,s.item,s.ordinal-1)
      JOIN webos_accounting.book prior ON prior.snapshot=old.snapshot AND ((prior.position=1 AND current.position=1) OR
        (prior.position>1 AND current.position>1 AND prior.local_id=current.local_id)) WHERE current.book=b;
    IF EXISTS (SELECT FROM webos_accounting.bank_statement s WHERE s.book=b AND s.status='done'
          AND NOT EXISTS (SELECT FROM webos_accounting.bank_statement old WHERE (old.book,old.id,old.status)=(previous_book,s.id,'done'))
          AND EXISTS (SELECT FROM webos_accounting.bank_statement old WHERE (old.book,old.account,old.status)=(previous_book,s.account,'done')
              AND old.statement_day>=s.statement_day)) THEN
        RAISE EXCEPTION 'Finish new statements after the preceding close' USING ERRCODE='22023';
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION webos_accounting.statement_line(jsonb),webos_accounting.statement_movement(bigint,text,text),
    webos_accounting.verify_statement_movements(bigint),webos_accounting.import_statements(bigint) FROM PUBLIC;

DO $$
DECLARE b bigint;
BEGIN
    FOR b IN SELECT DISTINCT book FROM webos_accounting.bank_statement WHERE status='done' LOOP
        PERFORM webos_accounting.verify_statement_movements(b);
    END LOOP;
END;
$$;
COMMIT;
