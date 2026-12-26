\pset format csv
\pset tuples_only on
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL client_min_messages = warning;

SELECT 'server', current_setting('server_version_num'), current_setting('data_checksums'),
       current_setting('shared_preload_libraries'), current_setting('search_path'), current_setting('vchordrq.probes');
SELECT 'database', pg_encoding_to_char(encoding), datlocprovider, datcollate, datctype, datlocale,
       datcollversion, pg_database_collation_actual_version(oid), datdba = current_user::regrole
FROM pg_database WHERE datname = current_database();
SELECT 'roles', count(*), count(*) FILTER (WHERE rolcanlogin), count(*) FILTER (WHERE rolsuper),
       bool_or(oid = current_user::regrole AND rolcanlogin AND rolsuper)
FROM pg_roles WHERE rolname !~ '^pg_';
SELECT 'settings', setdatabase = 0 AS global_scope, setrole = 0 AS all_roles,
       setrole = current_user::regrole AS app_role,
       md5(array_to_string(ARRAY(SELECT unnest(setconfig) ORDER BY 1), E'\n')) AS settings_fingerprint
FROM pg_db_role_setting WHERE setdatabase IN (0, (SELECT oid FROM pg_database WHERE datname = current_database()))
ORDER BY 2, 3, 4, 5;
SELECT 'extension', extname, extversion, nspname FROM pg_extension
JOIN pg_namespace ON extnamespace = pg_namespace.oid ORDER BY extname COLLATE "C";

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = current_database() AND datdba = current_user::regrole)
    OR (SELECT count(*) FROM pg_roles WHERE rolname !~ '^pg_') <> 1
    OR NOT EXISTS (SELECT 1 FROM pg_roles WHERE oid = current_user::regrole AND rolcanlogin AND rolsuper)
    OR EXISTS (SELECT 1 FROM pg_auth_members WHERE member = current_user::regrole)
    OR EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
               WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
                 AND c.relkind IN ('r', 'p', 'S') AND c.relowner <> current_user::regrole)
    OR current_setting('vchordrq.probes', true) IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'database ownership or vector probe setting does not match the source baseline';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                 JOIN pg_am a ON a.oid = c.relam WHERE a.amname = 'vchordrq') OR EXISTS (
    SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam
    WHERE a.amname IN ('vchordrq', 'vchordg', 'hnsw', 'ivfflat', 'vectors')
      AND NOT (indisvalid AND indisready AND indislive)
  ) THEN
    RAISE EXCEPTION 'missing VectorChord indexes or invalid vector index';
  END IF;
END $$;
SELECT 'vector-index', n.nspname, c.relname, pg_get_indexdef(c.oid), i.indisvalid, i.indisready, i.indislive
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE a.amname IN ('vchordrq', 'vchordg', 'hnsw', 'ivfflat', 'vectors')
ORDER BY n.nspname COLLATE "C", c.relname COLLATE "C";

SELECT format('SELECT %L, %L, count(*), %L FROM %I.%I', 'table-count', format('%I.%I', nspname, relname),
              relowner = current_user::regrole, nspname, relname)
FROM pg_class JOIN pg_namespace ON relnamespace = pg_namespace.oid
WHERE relkind IN ('r', 'p') AND nspname !~ '^pg_' AND nspname <> 'information_schema'
ORDER BY nspname COLLATE "C", relname COLLATE "C"
\gexec
SELECT format('SELECT %L, %L, last_value, is_called, %L FROM %I.%I', 'sequence',
              format('%I.%I', nspname, relname), relowner = current_user::regrole, nspname, relname)
FROM pg_class JOIN pg_namespace ON relnamespace = pg_namespace.oid
WHERE relkind = 'S' AND nspname !~ '^pg_' AND nspname <> 'information_schema'
ORDER BY nspname COLLATE "C", relname COLLATE "C"
\gexec
SELECT 'sequence-definition', schemaname, sequencename, data_type, start_value, min_value,
       max_value, increment_by, cycle, cache_size
FROM pg_sequences WHERE schemaname !~ '^pg_' AND schemaname <> 'information_schema'
ORDER BY schemaname COLLATE "C", sequencename COLLATE "C";
SELECT format($query$SELECT 'fingerprint', %L,
       encode(sha256(convert_to(coalesce(string_agg(digest, '' ORDER BY digest COLLATE "C"), ''), 'UTF8')), 'hex')
       FROM (SELECT encode(sha256(convert_to(to_jsonb(t)::text, 'UTF8')), 'hex') AS digest FROM public.%I t) rows$query$,
       relation, relation)
FROM unnest(ARRAY['system_metadata', 'asset', 'asset_file', 'person', 'user', 'album', 'album_asset']) AS relation
\gexec

SELECT 'asset-count', count(*) FROM public.asset;
SELECT 'original', "originalPath", "checksumAlgorithm", encode(checksum, 'hex') FROM public.asset;
SELECT 'file', path FROM public.asset_file
UNION ALL SELECT 'file', "profileImagePath" FROM public."user" WHERE "profileImagePath" <> ''
UNION ALL SELECT 'file', "thumbnailPath" FROM public.person WHERE "thumbnailPath" <> '';
ROLLBACK;
SELECT 'complete';
