#!/usr/bin/env bash

set -euo pipefail

readonly IMAGE="${SPILO_TEST_IMAGE:-${1:-}}"

if [[ -z "$IMAGE" ]]; then
    echo "usage: SPILO_TEST_IMAGE=<image> $0" >&2
    exit 2
fi

if ! docker info > /dev/null 2>&1; then
    echo "docker daemon is not available" >&2
    exit 2
fi

docker run --rm -i --entrypoint bash "$IMAGE" -seu <<'CONTAINER_SCRIPT'
readonly data_dir=/tmp/extensions-runtime-data
readonly socket_dir=/tmp/extensions-runtime-socket
readonly port=55433
readonly vault_key_dir=/run/secrets/pgsodium
readonly vault_key_file=${vault_key_dir}/vault-root-key

install -d -o postgres -g postgres "$data_dir" "$socket_dir"
install -d -m 0750 -o root -g postgres "$vault_key_dir"
printf '%s' 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f > "$vault_key_file"
chown root:postgres "$vault_key_file"
chmod 0440 "$vault_key_file"
su postgres -c "/usr/lib/postgresql/16/bin/initdb --auth-local=trust --auth-host=reject -D $data_dir" > /dev/null
if ! su postgres -c "/usr/lib/postgresql/16/bin/pg_ctl -D $data_dir -l /tmp/extensions-runtime-postgres.log -o '-k $socket_dir -p $port -c shared_preload_libraries=pg_bigm,pg_cron,supabase_vault,pg_search -c cron.database_name=postgres' -w start" > /dev/null; then
    cat /tmp/extensions-runtime-postgres.log >&2
    exit 1
fi
trap 'su postgres -c "/usr/lib/postgresql/16/bin/pg_ctl -D $data_dir -m fast -w stop" > /dev/null' EXIT

psql=(/usr/lib/postgresql/16/bin/psql -h "$socket_dir" -p "$port" -U postgres -v ON_ERROR_STOP=1)

"${psql[@]}" <<'SQL'
CREATE EXTENSION vector;
CREATE EXTENSION pg_bigm;
CREATE EXTENSION pg_cron;
CREATE EXTENSION pgcrypto;
CREATE EXTENSION http;
CREATE EXTENSION supabase_vault;
CREATE EXTENSION wrappers;
CREATE EXTENSION pgmq;
CREATE EXTENSION pg_search;

CREATE TABLE bigm_smoke (body text);
INSERT INTO bigm_smoke VALUES ('global search works'), ('other row');
CREATE INDEX bigm_smoke_idx ON bigm_smoke USING gin (body gin_bigm_ops);

CREATE TABLE search_smoke (id bigint PRIMARY KEY, body text);
INSERT INTO search_smoke VALUES (1, 'global search works'), (2, 'other row');
CREATE INDEX search_smoke_idx ON search_smoke USING bm25 (id, body) WITH (key_field='id');

CREATE FOREIGN DATA WRAPPER helloworld_wrapper
  HANDLER hello_world_fdw_handler
  VALIDATOR hello_world_fdw_validator;
CREATE SERVER helloworld_server
  FOREIGN DATA WRAPPER helloworld_wrapper;
CREATE FOREIGN TABLE helloworld_smoke (id bigint, col text)
  SERVER helloworld_server;

SELECT vault.create_secret('runtime-secret', 'runtime-test');

SELECT pgmq.create('runtime_queue');
SELECT pgmq.send('runtime_queue', '{"status":"ready"}'::jsonb);

DO $$
DECLARE
    cron_job_id bigint;
BEGIN
    IF NOT ('[1,2,3]'::vector = '[1,2,3]'::vector) THEN
        RAISE EXCEPTION 'vector smoke test failed';
    END IF;
    IF encode(digest('runtime-check', 'sha256'), 'hex') = '' THEN
        RAISE EXCEPTION 'pgcrypto smoke test failed';
    END IF;
    IF urlencode('hello world') <> 'hello+world' THEN
        RAISE EXCEPTION 'http smoke test failed';
    END IF;
    IF (SELECT count(*) FROM bigm_smoke WHERE body LIKE '%global%') <> 1 THEN
        RAISE EXCEPTION 'pg_bigm smoke test failed';
    END IF;
    IF (SELECT count(*) FROM search_smoke WHERE body @@@ 'global') <> 1 THEN
        RAISE EXCEPTION 'pg_search smoke test failed';
    END IF;
    IF NOT EXISTS (
        SELECT 1
          FROM helloworld_smoke
         WHERE id = 0
           AND col = 'Hello world'
    ) THEN
        RAISE EXCEPTION 'wrappers smoke test failed';
    END IF;
    IF NOT EXISTS (
        SELECT 1
          FROM vault.decrypted_secrets
         WHERE name = 'runtime-test'
           AND decrypted_secret = 'runtime-secret'
    ) THEN
        RAISE EXCEPTION 'supabase_vault smoke test failed';
    END IF;
    IF (SELECT count(*) FROM pgmq.read('runtime_queue', 30, 1)) <> 1 THEN
        RAISE EXCEPTION 'pgmq smoke test failed';
    END IF;

    cron_job_id := cron.schedule('cron-smoke', '0 0 1 1 *', 'SELECT 1');
    IF NOT cron.unschedule(cron_job_id) THEN
        RAISE EXCEPTION 'pg_cron smoke test failed';
    END IF;
END
$$;
SQL

for extension in vector pg_bigm pg_cron pgcrypto http supabase_vault wrappers pgmq pg_search; do
    installed=$("${psql[@]}" -tAc "SELECT count(*) FROM pg_extension WHERE extname = '$extension'")
    test "$installed" = "1"
done
CONTAINER_SCRIPT

echo "validated CREATE EXTENSION and runtime smoke tests for $IMAGE"
