#!/usr/bin/env bash

set -euo pipefail

readonly BASE_IMAGE="${SPILO_BASE_IMAGE:-docker.io/wallykk/spilo:14.8.0-pgvector-v0.8.0@sha256:0f9b27aebb1d6c45eb90374f548708aca36b8998b3d5996b41701dfd02f8aab5}"
readonly CANDIDATE_IMAGE="${SPILO_TEST_IMAGE:-${1:-}}"
readonly TEST_VOLUME="spilo-pg14-existing-data-${RANDOM}-$$"

if [[ -z "$CANDIDATE_IMAGE" ]]; then
    echo "usage: SPILO_TEST_IMAGE=<image> $0" >&2
    exit 2
fi

if ! docker info > /dev/null 2>&1; then
    echo "docker daemon is not available" >&2
    exit 2
fi

cleanup() {
    docker volume rm -f "$TEST_VOLUME" > /dev/null 2>&1 || true
}
trap cleanup EXIT

docker volume create "$TEST_VOLUME" > /dev/null

docker run --rm -i \
    --volume "$TEST_VOLUME:/var/lib/postgresql/extension-test" \
    --entrypoint bash \
    "$BASE_IMAGE" -seu <<'BASE_SCRIPT'
readonly data_dir=/var/lib/postgresql/extension-test/data
readonly socket_dir=/tmp/pg14-existing-data
readonly port=55432

install -d -o postgres -g postgres "$(dirname "$data_dir")" "$socket_dir"
chown postgres:postgres "$socket_dir"
su postgres -c "/usr/lib/postgresql/14/bin/initdb --auth-local=trust --auth-host=reject -D $data_dir" > /dev/null
su postgres -c "/usr/lib/postgresql/14/bin/pg_ctl -D $data_dir -o '-k $socket_dir -p $port' -w start" > /dev/null
trap 'su postgres -c "/usr/lib/postgresql/14/bin/pg_ctl -D $data_dir -m fast -w stop" > /dev/null' EXIT

/usr/lib/postgresql/14/bin/psql -h "$socket_dir" -p "$port" -U postgres -v ON_ERROR_STOP=1 <<'SQL'
CREATE EXTENSION vector;
CREATE TABLE existing_data_test (
  id integer PRIMARY KEY,
  embedding vector(3),
  payload text NOT NULL
);
INSERT INTO existing_data_test VALUES (1, '[1,2,3]', 'created-by-base-image');
SQL

actual_version=$(/usr/lib/postgresql/14/bin/psql -h "$socket_dir" -p "$port" -U postgres -tAc \
    "SELECT extversion FROM pg_extension WHERE extname = 'vector'")
test "$actual_version" = "0.8.0"
BASE_SCRIPT

docker run --rm -i \
    --volume "$TEST_VOLUME:/var/lib/postgresql/extension-test" \
    --entrypoint bash \
    "$CANDIDATE_IMAGE" -seu <<'CANDIDATE_SCRIPT'
readonly data_dir=/var/lib/postgresql/extension-test/data
readonly socket_dir=/tmp/pg14-existing-data
readonly port=55432

install -d -o postgres -g postgres "$socket_dir"
su postgres -c "/usr/lib/postgresql/14/bin/pg_ctl -D $data_dir -o '-k $socket_dir -p $port' -w start" > /dev/null
trap 'su postgres -c "/usr/lib/postgresql/14/bin/pg_ctl -D $data_dir -m fast -w stop" > /dev/null' EXIT

before_version=$(/usr/lib/postgresql/14/bin/psql -h "$socket_dir" -p "$port" -U postgres -tAc \
    "SELECT extversion FROM pg_extension WHERE extname = 'vector'")
test "$before_version" = "0.8.0"

row_count=$(/usr/lib/postgresql/14/bin/psql -h "$socket_dir" -p "$port" -U postgres -tAc \
    "SELECT count(*) FROM existing_data_test WHERE embedding = '[1,2,3]'::vector AND payload = 'created-by-base-image'")
test "$row_count" = "1"

/usr/lib/postgresql/14/bin/psql -h "$socket_dir" -p "$port" -U postgres -v ON_ERROR_STOP=1 \
    -c "ALTER EXTENSION vector UPDATE"

after_version=$(/usr/lib/postgresql/14/bin/psql -h "$socket_dir" -p "$port" -U postgres -tAc \
    "SELECT extversion FROM pg_extension WHERE extname = 'vector'")
test "$after_version" = "0.8.7"

row_count=$(/usr/lib/postgresql/14/bin/psql -h "$socket_dir" -p "$port" -U postgres -tAc \
    "SELECT count(*) FROM existing_data_test WHERE embedding = '[1,2,3]'::vector AND payload = 'created-by-base-image'")
test "$row_count" = "1"
CANDIDATE_SCRIPT

echo "validated existing PostgreSQL 14 data from the 14.8.0 CV lineage with the extensions image"
