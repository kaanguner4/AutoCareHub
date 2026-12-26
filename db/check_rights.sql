-- Proves the rights in database `autocare` after a load or a restore; stops with an error if one is wrong.
-- Read-only. Run as a superuser; the read-only login is AUTOCARE_RO_ROLE (default: loquein_ro).
\set ON_ERROR_STOP on
\getenv ro_role AUTOCARE_RO_ROLE
\if :{?ro_role}
\else
  \set ro_role loquein_ro
\endif

SELECT set_config('autocare.ro_role', :'ro_role', false) \g /dev/null

DO $$
DECLARE
    ro     text := current_setting('autocare.ro_role');
    tables int;
    bad    text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = ro AND rolcanlogin) THEN
        RAISE EXCEPTION 'login % does not exist', ro;
    END IF;
    -- PUBLIC (grantee 0) has no right on the database: neither CONNECT nor TEMPORARY.
    -- A NULL datacl means the built-in default, which gives PUBLIC both.
    SELECT string_agg(a.privilege_type, ', ') INTO bad
    FROM pg_database d, aclexplode(coalesce(d.datacl, acldefault('d', d.datdba))) a
    WHERE d.datname = current_database() AND a.grantee = 0;
    IF bad IS NOT NULL THEN
        RAISE EXCEPTION 'PUBLIC has % on database %', bad, current_database();
    END IF;
    IF NOT has_database_privilege(ro, current_database(), 'CONNECT')
       OR has_database_privilege(ro, current_database(), 'TEMPORARY')
       OR has_database_privilege(ro, current_database(), 'CREATE') THEN
        RAISE EXCEPTION '% must have CONNECT and nothing else on the database', ro;
    END IF;
    IF NOT has_schema_privilege(ro, 'public', 'USAGE') OR has_schema_privilege(ro, 'public', 'CREATE') THEN
        RAISE EXCEPTION '% must have USAGE and nothing else on schema public', ro;
    END IF;
    SELECT count(*), string_agg(c.relname, ', ')
             FILTER (WHERE NOT has_table_privilege(ro, c.oid, 'SELECT')
                        OR has_table_privilege(ro, c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'))
      INTO tables, bad
    FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm');
    IF tables = 0 OR bad IS NOT NULL THEN
        RAISE EXCEPTION '% must have SELECT and nothing else on every table (% tables; wrong: %)', ro, tables, bad;
    END IF;
    SELECT string_agg(c.relname, ', ') INTO bad
    FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r'
      AND NOT (has_table_privilege('autocare_app', c.oid, 'SELECT') AND has_table_privilege('autocare_app', c.oid, 'INSERT')
               AND has_table_privilege('autocare_app', c.oid, 'UPDATE') AND has_table_privilege('autocare_app', c.oid, 'DELETE'));
    IF bad IS NOT NULL THEN
        RAISE EXCEPTION 'autocare_app lacks a right on: %', bad;
    END IF;
END $$;

SELECT format('rights ok: %s reads %s tables and cannot write; PUBLIC has nothing on the database',
              :'ro_role', count(*)) AS result
FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' \gset
\echo :result
