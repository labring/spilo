#!/usr/bin/env bash
#
# Validate the KubeBlocks 0.8 PostgreSQL 14 pgvector image:
#   1. the image keeps the base image's PostgreSQL package and command;
#   2. a new database gets pgvector 0.8.7;
#   3. data and indexes created by the original KB 0.8 image (pgvector 0.5.0)
#      keep working after the image switch and after ALTER EXTENSION vector UPDATE.

set -euo pipefail

readonly CANDIDATE_IMAGE="${SPILO_TEST_IMAGE:-${1:-}}"
readonly BASE_IMAGE="${SPILO_BASE_IMAGE:-docker.io/apecloud/spilo:14.8.0-pgvector-v0.5.0@sha256:f79b43e418e8d505aa3a9c073c19de7a2ae75cd101b8fb1ffd8d1ebe44273868}"
readonly EXPECTED_ARCHITECTURE="${EXPECTED_ARCHITECTURE:-amd64}"
readonly EXPECTED_IMAGE_VERSION="${EXPECTED_IMAGE_VERSION:-14.8.0-pgvector-v0.8.7}"
readonly EXPECTED_POSTGRES_VERSION="${EXPECTED_POSTGRES_VERSION:-14.10}"
readonly EXPECTED_POSTGRES_PACKAGE_VERSION="${EXPECTED_POSTGRES_PACKAGE_VERSION:-14.10-1.pgdg22.04+1}"
readonly EXPECTED_OLD_VECTOR_VERSION="${EXPECTED_OLD_VECTOR_VERSION:-0.5.0}"
readonly EXPECTED_VECTOR_VERSION="${EXPECTED_VECTOR_VERSION:-0.8.7}"
readonly TEST_VOLUME="spilo-kb08-pgvector-${RANDOM}-$$"

if [[ -z "$CANDIDATE_IMAGE" ]]; then
    echo "usage: SPILO_TEST_IMAGE=<image> $0" >&2
    exit 2
fi

if ! docker info > /dev/null 2>&1; then
    echo "docker daemon is not available" >&2
    exit 2
fi

fail() {
    echo "$*" >&2
    exit 1
}

label() {
    docker image inspect --format "{{ index .Config.Labels \"$2\" }}" "$1"
}

# ---------------------------------------------------------------------------
# 1. Image contract
# ---------------------------------------------------------------------------
actual=$(docker image inspect --format '{{ .Architecture }}' "$CANDIDATE_IMAGE")
[[ "$actual" == "$EXPECTED_ARCHITECTURE" ]] || fail "expected architecture $EXPECTED_ARCHITECTURE, got $actual"

actual=$(label "$CANDIDATE_IMAGE" org.opencontainers.image.base.name)
[[ "$actual" == "$BASE_IMAGE" ]] || fail "expected base image $BASE_IMAGE, got ${actual:-unknown}"

actual=$(label "$CANDIDATE_IMAGE" org.opencontainers.image.version)
[[ "$actual" == "$EXPECTED_IMAGE_VERSION" ]] || fail "expected image version $EXPECTED_IMAGE_VERSION, got ${actual:-unknown}"

actual=$(docker image inspect --format '{{ json .Config.Cmd }}' "$CANDIDATE_IMAGE")
[[ "$actual" == '["/bin/sh","/launch.sh","init"]' ]] || fail "unexpected image command $actual"

# The candidate must keep the base image's environment, so Spilo/Patroni behave the same.
docker image inspect "$BASE_IMAGE" > /dev/null 2>&1 \
    || docker pull --quiet --platform "linux/${EXPECTED_ARCHITECTURE}" "$BASE_IMAGE" > /dev/null
base_env=$(docker image inspect --format '{{ json .Config.Env }}' "$BASE_IMAGE")
candidate_env=$(docker image inspect --format '{{ json .Config.Env }}' "$CANDIDATE_IMAGE")
[[ "$base_env" == "$candidate_env" ]] || fail "image environment differs from the base image"

docker run --rm -i \
    --env EXPECTED_POSTGRES_VERSION="$EXPECTED_POSTGRES_VERSION" \
    --env EXPECTED_POSTGRES_PACKAGE_VERSION="$EXPECTED_POSTGRES_PACKAGE_VERSION" \
    --env EXPECTED_VECTOR_VERSION="$EXPECTED_VECTOR_VERSION" \
    --entrypoint bash \
    "$CANDIDATE_IMAGE" -seu <<'CONTRACT_SCRIPT'
actual=$(/usr/lib/postgresql/14/bin/postgres --version | awk '{print $3}')
[[ "$actual" == "$EXPECTED_POSTGRES_VERSION" ]] || { echo "expected PostgreSQL $EXPECTED_POSTGRES_VERSION, got $actual" >&2; exit 1; }

actual=$(dpkg-query -W -f='${Version}' postgresql-14)
[[ "$actual" == "$EXPECTED_POSTGRES_PACKAGE_VERSION" ]] || { echo "expected postgresql-14 $EXPECTED_POSTGRES_PACKAGE_VERSION, got $actual" >&2; exit 1; }

# No build toolchain or server headers package may leak into the runtime image.
for pkg in postgresql-server-dev-14 build-essential; do
    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
        echo "build package leaked into the runtime image: $pkg" >&2
        exit 1
    fi
done

grep -qx "default_version = '${EXPECTED_VECTOR_VERSION}'" /usr/share/postgresql/14/extension/vector.control
if ldd /usr/lib/postgresql/14/lib/vector.so | grep -q 'not found'; then
    ldd /usr/lib/postgresql/14/lib/vector.so >&2
    exit 1
fi
test -x /launch.sh
test -r /usr/share/doc/postgresql-14-pgvector/LICENSE
CONTRACT_SCRIPT
echo "ok: image contract"

# ---------------------------------------------------------------------------
# 2 + 3. Existing 0.5.0 data from the base image, then the candidate image
# ---------------------------------------------------------------------------
cleanup() {
    docker volume rm -f "$TEST_VOLUME" > /dev/null 2>&1 || true
}
trap cleanup EXIT
docker volume create "$TEST_VOLUME" > /dev/null

# Shared helper sourced by both containers.
read -r -d '' PG_HELPERS <<'HELPERS' || true
readonly data_dir=/var/lib/postgresql/kb08-pgvector/data
readonly socket_dir=/tmp/kb08-pgvector
readonly port=55432
psql_q() {
    /usr/lib/postgresql/14/bin/psql -h "$socket_dir" -p "$port" -U postgres -v ON_ERROR_STOP=1 -q "$@"
}
start_pg() {
    install -d -o postgres -g postgres "$socket_dir"
    su postgres -c "/usr/lib/postgresql/14/bin/pg_ctl -D $data_dir -o '-k $socket_dir -p $port' -w start" > /dev/null
    trap 'su postgres -c "/usr/lib/postgresql/14/bin/pg_ctl -D $data_dir -m fast -w stop" > /dev/null' EXIT
}
HELPERS

docker run --rm -i \
    --volume "$TEST_VOLUME:/var/lib/postgresql/kb08-pgvector" \
    --env PG_HELPERS="$PG_HELPERS" \
    --env EXPECTED_OLD_VECTOR_VERSION="$EXPECTED_OLD_VECTOR_VERSION" \
    --entrypoint bash \
    "$BASE_IMAGE" -seu <<'BASE_SCRIPT'
eval "$PG_HELPERS"
install -d -o postgres -g postgres "$(dirname "$data_dir")"
su postgres -c "/usr/lib/postgresql/14/bin/initdb --auth-local=trust --auth-host=reject -D $data_dir" > /dev/null
start_pg

psql_q -q <<'SQL'
CREATE EXTENSION vector;
CREATE TABLE kb08_items (
  id bigint PRIMARY KEY,
  embedding vector(3) NOT NULL,
  payload text NOT NULL
);
INSERT INTO kb08_items
SELECT i, ARRAY[i % 7, i % 11, i % 13]::real[]::vector, 'created-by-kb08-base-image'
FROM generate_series(1, 2000) AS i;
CREATE INDEX kb08_items_hnsw ON kb08_items USING hnsw (embedding vector_l2_ops);
CREATE INDEX kb08_items_ivf ON kb08_items USING ivfflat (embedding vector_cosine_ops) WITH (lists = 10);
SQL

actual=$(psql_q -tAc "SELECT extversion FROM pg_extension WHERE extname = 'vector'")
[[ "$actual" == "$EXPECTED_OLD_VECTOR_VERSION" ]] || { echo "base image created vector $actual" >&2; exit 1; }
BASE_SCRIPT
echo "ok: created pgvector ${EXPECTED_OLD_VECTOR_VERSION} data with the base image"

docker run --rm -i \
    --volume "$TEST_VOLUME:/var/lib/postgresql/kb08-pgvector" \
    --env PG_HELPERS="$PG_HELPERS" \
    --env EXPECTED_OLD_VECTOR_VERSION="$EXPECTED_OLD_VECTOR_VERSION" \
    --env EXPECTED_VECTOR_VERSION="$EXPECTED_VECTOR_VERSION" \
    --entrypoint bash \
    "$CANDIDATE_IMAGE" -seu <<'CANDIDATE_SCRIPT'
eval "$PG_HELPERS"
start_pg

check_index_queries() {
    # Force each index in turn and compare with an exact sequential scan.
    local exact hnsw ivf
    exact=$(psql_q -tA <<'SQL'
SET enable_indexscan = off; SET enable_bitmapscan = off;
SELECT id FROM kb08_items ORDER BY embedding <-> '[3,3,3]', id LIMIT 1;
SQL
)
    hnsw=$(psql_q -tA <<'SQL'
SET enable_seqscan = off;
SELECT id FROM kb08_items ORDER BY embedding <-> '[3,3,3]' LIMIT 1;
SQL
)
    ivf=$(psql_q -tA <<'SQL'
SET enable_seqscan = off; SET ivfflat.probes = 10;
SELECT count(*) FROM (SELECT id FROM kb08_items ORDER BY embedding <=> '[1,2,3]' LIMIT 5) s;
SQL
)
    psql_q -tA -c "SET enable_seqscan = off; EXPLAIN SELECT id FROM kb08_items ORDER BY embedding <-> '[3,3,3]' LIMIT 1" \
        | grep -q 'kb08_items_hnsw' || { echo "HNSW index not used" >&2; exit 1; }
    psql_q -tA -c "SET enable_seqscan = off; EXPLAIN SELECT id FROM kb08_items ORDER BY embedding <=> '[1,2,3]' LIMIT 1" \
        | grep -q 'kb08_items_ivf' || { echo "IVFFlat index not used" >&2; exit 1; }
    # Ties are possible, so check the HNSW hit has the exact minimal distance.
    psql_q -tA -c "SELECT (SELECT embedding <-> '[3,3,3]' FROM kb08_items WHERE id = ${hnsw}) =
                          (SELECT embedding <-> '[3,3,3]' FROM kb08_items WHERE id = ${exact})" \
        | grep -qx t || { echo "HNSW result $hnsw is not a nearest neighbour (exact $exact)" >&2; exit 1; }
    [[ "$ivf" == 5 ]] || { echo "IVFFlat returned $ivf rows" >&2; exit 1; }
}

actual=$(psql_q -tAc "SELECT extversion FROM pg_extension WHERE extname = 'vector'")
[[ "$actual" == "$EXPECTED_OLD_VECTOR_VERSION" ]] || { echo "before update: vector $actual" >&2; exit 1; }

# New library with the old SQL definitions: this is the state right after the image switch.
check_index_queries
echo "ok: ${EXPECTED_OLD_VECTOR_VERSION} objects work with the ${EXPECTED_VECTOR_VERSION} library"

psql_q -q -c "ALTER EXTENSION vector UPDATE"
actual=$(psql_q -tAc "SELECT extversion FROM pg_extension WHERE extname = 'vector'")
[[ "$actual" == "$EXPECTED_VECTOR_VERSION" ]] || { echo "after update: vector $actual" >&2; exit 1; }
check_index_queries

rows=$(psql_q -tAc "SELECT count(*) FROM kb08_items WHERE payload = 'created-by-kb08-base-image'")
[[ "$rows" == 2000 ]] || { echo "expected 2000 rows, got $rows" >&2; exit 1; }

# Writes into the old indexes and a rebuild with the new version.
psql_q -q <<'SQL'
INSERT INTO kb08_items VALUES (100001, '[100,100,100]', 'written-after-update');
REINDEX INDEX kb08_items_hnsw;
REINDEX INDEX kb08_items_ivf;
SQL
hit=$(psql_q -tA -c "SET enable_seqscan = off; SELECT id FROM kb08_items ORDER BY embedding <-> '[100,100,100]' LIMIT 1")
[[ "$hit" == 100001 ]] || { echo "HNSW after insert+reindex returned $hit" >&2; exit 1; }
echo "ok: ALTER EXTENSION vector UPDATE to ${EXPECTED_VECTOR_VERSION} kept data and indexes"

# A new database gets the new version directly, with features added after 0.5.0.
psql_q -q -c "CREATE DATABASE kb08_fresh"
/usr/lib/postgresql/14/bin/psql -h "$socket_dir" -p "$port" -U postgres -d kb08_fresh -v ON_ERROR_STOP=1 -qtA <<'SQL' > /tmp/fresh.out
CREATE EXTENSION vector;
SELECT extversion FROM pg_extension WHERE extname = 'vector';
CREATE TABLE fresh (id bigint PRIMARY KEY, v vector(3), h halfvec(3), s sparsevec(5));
INSERT INTO fresh VALUES (1, '[1,2,3]', '[1,2,3]', '{1:1,3:2}/5'), (2, '[1,2,4]', '[1,2,4]', '{2:1}/5');
CREATE INDEX ON fresh USING hnsw (v vector_l2_ops);
CREATE INDEX ON fresh USING hnsw (h halfvec_l2_ops);
SET hnsw.iterative_scan = relaxed_order;
SELECT vector_dims('[1,2,3]'::vector) = 3
   AND (SELECT id FROM fresh ORDER BY h <-> '[1,2,3]' LIMIT 1) = 1
   AND l2_distance('{1:1,3:2}/5'::sparsevec, '{1:1,3:2}/5'::sparsevec) = 0
   AND binary_quantize('[1,-1,2]'::vector)::text = '101';
SQL
mapfile -t fresh < /tmp/fresh.out
[[ "${fresh[0]}" == "$EXPECTED_VECTOR_VERSION" && "${fresh[-1]}" == t ]] \
    || { echo "fresh database check failed: ${fresh[*]}" >&2; exit 1; }
echo "ok: CREATE EXTENSION vector gives ${EXPECTED_VECTOR_VERSION} with halfvec/sparsevec/iterative scan"
CANDIDATE_SCRIPT

echo "validated KubeBlocks 0.8 PostgreSQL 14 image ${CANDIDATE_IMAGE} with pgvector ${EXPECTED_VECTOR_VERSION}"
