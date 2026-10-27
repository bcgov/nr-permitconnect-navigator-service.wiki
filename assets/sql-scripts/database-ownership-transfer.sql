-- Run against the crunchy database as postgres. Preview by default; -v apply=on executes.
DO $check$
BEGIN
  IF current_database() <> 'crunchy' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION 'Connect to the crunchy database as postgres';
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'crunchy') THEN
    RAISE EXCEPTION 'Application role crunchy does not exist';
  END IF;
END
$check$;

CREATE TEMP TABLE ownership_transfer_plan AS
SELECT 0 AS priority, 'database' AS kind, d.datname::text AS object_name,
       format('ALTER DATABASE %I OWNER TO crunchy;', d.datname) AS ddl
FROM pg_database d
WHERE d.datname = current_database()
  AND pg_get_userbyid(d.datdba) = 'postgres'

UNION ALL

SELECT 10, 'schema', n.nspname,
       format('ALTER SCHEMA %I OWNER TO crunchy;', n.nspname)
FROM pg_namespace n
WHERE n.nspname IN ('audit', 'yars')
  AND pg_get_userbyid(n.nspowner) = 'postgres'

UNION ALL

SELECT CASE c.relkind WHEN 'r' THEN 20 WHEN 'p' THEN 20
                      WHEN 'S' THEN 30 ELSE 40 END,
       CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned table'
                      WHEN 'S' THEN 'sequence' WHEN 'v' THEN 'view'
                      WHEN 'm' THEN 'materialized view' END,
       format('%I.%I', n.nspname, c.relname),
       format('ALTER %s %I.%I OWNER TO crunchy;',
              CASE c.relkind WHEN 'r' THEN 'TABLE' WHEN 'p' THEN 'TABLE'
                             WHEN 'S' THEN 'SEQUENCE' WHEN 'v' THEN 'VIEW'
                             WHEN 'm' THEN 'MATERIALIZED VIEW' END,
              n.nspname, c.relname)
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('public', 'audit', 'yars')
  AND c.relkind IN ('r', 'p', 'S', 'v', 'm')
  AND pg_get_userbyid(c.relowner) = 'postgres'
  AND NOT EXISTS (
    SELECT 1 FROM pg_depend d
    WHERE d.classid = 'pg_class'::regclass
      AND d.objid = c.oid AND d.deptype = 'e'
  )
  AND NOT (
    c.relkind = 'S' AND EXISTS (
      SELECT 1 FROM pg_depend d
      WHERE d.classid = 'pg_class'::regclass
        AND d.objid = c.oid AND d.deptype IN ('a', 'i')
    )
  )

UNION ALL

SELECT 50, CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END,
       format('%I.%I(%s)', n.nspname, p.proname,
              pg_get_function_identity_arguments(p.oid)),
       format('ALTER %s %I.%I(%s) OWNER TO crunchy;',
              CASE p.prokind WHEN 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END,
              n.nspname, p.proname, pg_get_function_identity_arguments(p.oid))
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname IN ('public', 'audit', 'yars')
  AND p.prokind IN ('f', 'p')
  AND pg_get_userbyid(p.proowner) = 'postgres'
  AND NOT EXISTS (
    SELECT 1 FROM pg_depend d
    WHERE d.classid = 'pg_proc'::regclass
      AND d.objid = p.oid AND d.deptype = 'e'
  )

UNION ALL

SELECT 60, CASE t.typtype WHEN 'e' THEN 'enum' ELSE 'domain' END,
       format('%I.%I', n.nspname, t.typname),
       format('ALTER TYPE %I.%I OWNER TO crunchy;', n.nspname, t.typname)
FROM pg_type t
JOIN pg_namespace n ON n.oid = t.typnamespace
WHERE n.nspname IN ('public', 'audit', 'yars')
  AND t.typtype IN ('e', 'd')
  AND pg_get_userbyid(t.typowner) = 'postgres'
  AND NOT EXISTS (
    SELECT 1 FROM pg_depend d
    WHERE d.classid = 'pg_type'::regclass
      AND d.objid = t.oid AND d.deptype = 'e'
  );

SELECT priority, kind, object_name, ddl
FROM ownership_transfer_plan
ORDER BY priority, object_name;

\if :{?apply}
  \if :apply
    DO $transfer$
    DECLARE
      item record;
    BEGIN
      FOR item IN
        SELECT ddl FROM ownership_transfer_plan ORDER BY priority, object_name
      LOOP
        EXECUTE item.ddl;
      END LOOP;
    END
    $transfer$;
  \else
    \echo 'Preview only. Use -v apply=on to transfer the planned owners.'
  \endif
\else
  \echo 'Preview only. Use -v apply=on to transfer the planned owners.'
\endif
