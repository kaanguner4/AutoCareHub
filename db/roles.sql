-- AutoCare Türkiye — login roles. Run with psql (>= 15) while connected to database `autocare`
-- as a superuser, AFTER db/schema.sql. Idempotent: safe to run again.
--
-- Two logins: autocare_app (the web app: DML on the application tables) and one read-only login for
-- Loquein. The name of the read-only login comes from AUTOCARE_RO_ROLE (default: loquein_ro).
--
-- Passwords are NOT in this file. psql reads them from the environment at run time:
--   AUTOCARE_APP_PASSWORD  -> autocare_app, set at every run (the app reads the same value)
--   SQLBUDDY_RO_PASSWORD   -> the read-only login, set ONLY when this run creates the login, or when
--                             AUTOCARE_RO_SET_PASSWORD=1. An existing login keeps its password: it may have
--                             been changed by hand, and Loquein has the current one stored.
-- seed/load.sh passes them into the psql process. DROP DATABASE removes every right inside the database but
-- no login, so after each load this file gives the rights back; db/check_rights.sql then proves them.

\set ON_ERROR_STOP on
\getenv app_pw AUTOCARE_APP_PASSWORD
\getenv ro_pw SQLBUDDY_RO_PASSWORD
\getenv ro_role AUTOCARE_RO_ROLE
\getenv ro_set_pw AUTOCARE_RO_SET_PASSWORD
\if :{?ro_role}
\else
  \set ro_role loquein_ro
\endif
\if :{?ro_set_pw}
\else
  \set ro_set_pw 0
\endif
\if :{?app_pw}
\else
  DO $$ BEGIN RAISE EXCEPTION 'AUTOCARE_APP_PASSWORD is not set in the environment'; END $$;
\endif

SELECT :'ro_role' ~ '^[a-z_][a-z0-9_]{0,62}$'
       AND :'ro_role' NOT IN ('postgres', 'autocare_app', 'public')
       AND :'ro_role' !~ '^pg_'                                             AS ro_name_ok,
       NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'ro_role')       AS ro_is_new,
       NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'autocare_app')   AS app_is_new \gset
\if :ro_name_ok
\else
  DO $$ BEGIN RAISE EXCEPTION 'AUTOCARE_RO_ROLE is not a usable role name'; END $$;
\endif

\if :app_is_new
  CREATE ROLE autocare_app LOGIN;
\endif
\if :ro_is_new
  CREATE ROLE :"ro_role" LOGIN;
  \set ro_set_pw 1
\endif

ALTER ROLE autocare_app NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS INHERIT;
ALTER ROLE :"ro_role"   NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT;

-- psql substitutes :'var' as a quoted literal; the value is not echoed.
ALTER ROLE autocare_app PASSWORD :'app_pw';
\if :ro_set_pw
  \if :{?ro_pw}
    ALTER ROLE :"ro_role" PASSWORD :'ro_pw';
  \else
    DO $$ BEGIN RAISE EXCEPTION 'SQLBUDDY_RO_PASSWORD is not set in the environment'; END $$;
  \endif
\endif
\unset app_pw
\unset ro_pw

-- Extra guard for the read-only login (a session default, not a privilege).
ALTER ROLE :"ro_role" SET default_transaction_read_only = on;

-- Database: nobody gets anything by default (removes PUBLIC's CONNECT and TEMPORARY, which every new
-- database has).
REVOKE ALL ON DATABASE autocare FROM PUBLIC;
REVOKE ALL ON DATABASE autocare FROM :"ro_role";
GRANT CONNECT ON DATABASE autocare TO autocare_app, :"ro_role";

-- Schema: use only, never create.
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO autocare_app, :"ro_role";

-- autocare_app: DML on all application tables, sequences for identity inserts.
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO autocare_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO autocare_app;

-- Read-only login: SELECT on all tables, nothing else.
GRANT SELECT ON ALL TABLES IN SCHEMA public TO :"ro_role";

-- Same rights on tables created later by the owner (the role running this script).
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO autocare_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO autocare_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO :"ro_role";
