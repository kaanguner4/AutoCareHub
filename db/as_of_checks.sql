-- Checks of a loaded database made with seed/generate.py --as-of; stops with an error if one fails.
--   docker compose exec -T db psql -U postgres -d autocare -v as_of=2027-01-01 < db/as_of_checks.sql
-- Read-only. (COPY has already enforced every key and CHECK; this confirms that none is switched off.)
\set ON_ERROR_STOP on
SELECT set_config('autocare.as_of', :'as_of', false) \g /dev/null

DO $$
DECLARE
    today   date := current_setting('autocare.as_of')::date;
    day_end timestamptz := (today + 1)::timestamp AT TIME ZONE 'Europe/Istanbul';
    n       bigint;
    r       record;
BEGIN
    SELECT count(*) INTO n FROM pg_constraint c
    WHERE c.connamespace = 'public'::regnamespace AND c.contype IN ('f', 'c') AND NOT c.convalidated;
    IF n > 0 THEN RAISE EXCEPTION '% foreign keys or CHECKs are not validated', n; END IF;
    SELECT count(*) INTO n FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
    WHERE c.relnamespace = 'public'::regnamespace AND t.tgenabled <> 'O';
    IF n > 0 THEN RAISE EXCEPTION '% foreign key triggers are switched off', n; END IF;

    -- nothing that has happened lies after the as-of day
    FOR r IN SELECT * FROM (VALUES
        ('work_orders', 'opened_at'), ('work_orders', 'closed_at'), ('invoices', 'issued_at'), ('payments', 'paid_at'),
        ('reviews', 'created_at'), ('stock_movements', 'moved_at'), ('stock_levels', 'updated_at'),
        ('purchase_orders', 'ordered_at'), ('purchase_orders', 'received_at'), ('customers', 'created_at'),
        ('vehicles', 'created_at'), ('app_users', 'created_at'), ('appointments', 'requested_at')) v (tab, col) LOOP
        EXECUTE format('SELECT count(*) FROM %I WHERE %I >= $1', r.tab, r.col) INTO n USING day_end;
        IF n > 0 THEN RAISE EXCEPTION '% rows of %.% lie after %', n, r.tab, r.col, today; END IF;
    END LOOP;

    SELECT count(*) INTO n FROM appointments
    WHERE scheduled_for >= day_end AND status NOT IN ('pending', 'confirmed');
    IF n > 0 THEN RAISE EXCEPTION '% later appointments are neither pending nor confirmed', n; END IF;
    SELECT count(*) INTO n FROM appointments
    WHERE scheduled_for < day_end - interval '1 day' AND status IN ('pending', 'confirmed');
    IF n > 0 THEN RAISE EXCEPTION '% past appointments have no outcome', n; END IF;
    SELECT count(*) INTO n FROM invoices WHERE status IN ('unpaid', 'partially_paid') AND due_on < today;
    IF n > 0 THEN RAISE EXCEPTION '% invoices past their due date are not marked overdue', n; END IF;

    -- the month before the as-of day is full: work orders closed on every working day
    SELECT count(*) INTO n
    FROM generate_series(date_trunc('month', today - 1), today - 1, interval '1 day') d
    WHERE extract(isodow FROM d) < 7
      AND NOT EXISTS (SELECT 1 FROM work_orders w WHERE w.closed_at >= d AND w.closed_at < d + interval '1 day');
    IF n > 0 THEN RAISE EXCEPTION '% working days before % without a closed work order', n, today; END IF;
END $$;
\echo as-of checks ok
