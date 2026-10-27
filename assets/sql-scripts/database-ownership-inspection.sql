-- Read-only ownership inventory. Connect to the target database before running.
SELECT current_database() AS database, current_user AS connected_as;

WITH objects AS (
  SELECT 'pg_database'::regclass AS catalog, d.oid AS object_oid,
         '(database)'::text AS schema_name, 'database'::text AS kind,
         d.datname::text AS object_name, d.datdba AS owner_oid
  FROM pg_database d
  WHERE d.datname = current_database()

  UNION ALL
  SELECT 'pg_namespace'::regclass, n.oid, n.nspname, 'schema',
         n.nspname, n.nspowner
  FROM pg_namespace n
  WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^pg_(toast|temp)'

  UNION ALL
  SELECT 'pg_class'::regclass, c.oid, n.nspname,
         CASE c.relkind
           WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned table'
           WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view'
           WHEN 'S' THEN 'sequence' WHEN 'f' THEN 'foreign table'
           WHEN 'i' THEN 'index' WHEN 'I' THEN 'partitioned index'
         END,
         c.relname, c.relowner
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f', 'i', 'I')
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^pg_(toast|temp)'

  UNION ALL
  SELECT 'pg_proc'::regclass, p.oid, n.nspname,
         CASE p.prokind
           WHEN 'p' THEN 'procedure' WHEN 'a' THEN 'aggregate'
           WHEN 'w' THEN 'window function' ELSE 'function'
         END,
         p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
         p.proowner
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^pg_(toast|temp)'

  UNION ALL
  SELECT 'pg_type'::regclass, t.oid, n.nspname,
         CASE t.typtype WHEN 'e' THEN 'enum' ELSE 'domain' END,
         t.typname, t.typowner
  FROM pg_type t
  JOIN pg_namespace n ON n.oid = t.typnamespace
  WHERE t.typtype IN ('e', 'd')
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^pg_(toast|temp)'

  UNION ALL
  SELECT 'pg_extension'::regclass, e.oid, '(extension)',
         'extension', e.extname, e.extowner
  FROM pg_extension e

  UNION ALL
  SELECT 'pg_event_trigger'::regclass, e.oid, '(database)',
         'event trigger', e.evtname, e.evtowner
  FROM pg_event_trigger e
)
SELECT o.schema_name, o.kind, o.object_name,
       pg_get_userbyid(o.owner_oid) AS owner,
       e.extname AS extension_member_of
FROM objects o
LEFT JOIN pg_depend dep
  ON dep.classid = o.catalog
 AND dep.objid = o.object_oid
 AND dep.deptype = 'e'
LEFT JOIN pg_extension e ON e.oid = dep.refobjid
ORDER BY o.schema_name, o.kind, o.object_name;
