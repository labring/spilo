#!/usr/bin/env bash
#
# Validate one KubeBlocks 0.8 or 0.9 pgvector image:
#   1. the image keeps the base image's PostgreSQL package, environment and command;
#   2. data and indexes created by the original KB image (its old pgvector)
#      keep working after the image switch and after ALTER EXTENSION vector UPDATE;
#   3. a new database gets pgvector 0.8.7.
#
# usage: CV=<cv> SPILO_TEST_IMAGE=<image> test.sh
# The expected values for the CV come from versions.tsv (via build.sh --env).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly HERE
readonly CANDIDATE_IMAGE="${SPILO_TEST_IMAGE:-}"
readonly EXPECTED_ARCHITECTURE="${EXPECTED_ARCHITECTURE:-amd64}"

if [[ -z "${CV:-}" || -z "$CANDIDATE_IMAGE" ]]; then
    echo "usage: CV=<cv> SPILO_TEST_IMAGE=<image> $0" >&2
    exit 2
fi

cv_env=$("$HERE/build.sh" --env "$CV")
while IFS='=' read -r key value; do
    declare -r "$key=$value"
done <<< "$cv_env"
# The release workflow may override the image version it publishes.
readonly EXPECTED_IMAGE_VERSION="${EXPECTED_IMAGE_VERSION:-$IMAGE_VERSION}"
readonly TEST_VOLUME="spilo-kb08-pgvector-${CV//./-}-${RANDOM}-$$"

if ! docker info > /dev/null 2>&1; then
    echo "docker daemon is not available" >&2
    exit 2
fi

fail() {
    echo "[$CV] $*" >&2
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

actual=$(label "$CANDIDATE_IMAGE" io.labring.spilo.postgresql.cv-lineage)
[[ "$actual" == "postgresql-$SERVICE_VERSION" ]] || fail "expected CV lineage postgresql-$SERVICE_VERSION, got ${actual:-unknown}"

actual=$(label "$CANDIDATE_IMAGE" io.labring.spilo.kubeblocks.version)
[[ "$actual" == "$KB_VERSION" ]] || fail "expected KubeBlocks version $KB_VERSION, got ${actual:-unknown}"

actual=$(docker image inspect --format '{{ json .Config.Cmd }}' "$CANDIDATE_IMAGE")
[[ "$actual" == '["/bin/sh","/launch.sh","init"]' ]] || fail "unexpected image command $actual"

# The candidate must keep the base image's environment, so Spilo/Patroni behave the same.
docker image inspect "$BASE_IMAGE" > /dev/null 2>&1 \
    || docker pull --quiet --platform "linux/${EXPECTED_ARCHITECTURE}" "$BASE_IMAGE" > /dev/null
base_env=$(docker image inspect --format '{{ json .Config.Env }}' "$BASE_IMAGE")
candidate_env=$(docker image inspect --format '{{ json .Config.Env }}' "$CANDIDATE_IMAGE")
[[ "$base_env" == "$candidate_env" ]] || fail "image environment differs from the base image"

docker run --rm -i \
    --env PG_MAJOR="$PG_MAJOR" \
    --env POSTGRES_VERSION="$POSTGRES_VERSION" \
    --env POSTGRES_PACKAGE_VERSION="$POSTGRES_PACKAGE_VERSION" \
    --env PGVECTOR_VERSION="$PGVECTOR_VERSION" \
    --entrypoint bash \
    "$CANDIDATE_IMAGE" -seu <<'CONTRACT_SCRIPT'
actual=$(/usr/lib/postgresql/$PG_MAJOR/bin/postgres --version | awk '{print $3}')
[[ "$actual" == "$POSTGRES_VERSION" ]] || { echo "expected PostgreSQL $POSTGRES_VERSION, got $actual" >&2; exit 1; }

actual=$(dpkg-query -W -f='${Version}' "postgresql-$PG_MAJOR")
[[ "$actual" == "$POSTGRES_PACKAGE_VERSION" ]] || { echo "expected postgresql-$PG_MAJOR $POSTGRES_PACKAGE_VERSION, got $actual" >&2; exit 1; }

# No build toolchain or server headers package may leak into the runtime image.
for pkg in "postgresql-server-dev-$PG_MAJOR" build-essential; do
    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
        echo "build package leaked into the runtime image: $pkg" >&2
        exit 1
    fi
done

grep -qx "default_version = '${PGVECTOR_VERSION}'" "/usr/share/postgresql/$PG_MAJOR/extension/vector.control"
if ldd "/usr/lib/postgresql/$PG_MAJOR/lib/vector.so" | grep -q 'not found'; then
    ldd "/usr/lib/postgresql/$PG_MAJOR/lib/vector.so" >&2
    exit 1
fi
test -x /launch.sh
test -r "/usr/share/doc/postgresql-$PG_MAJOR-pgvector/LICENSE"
CONTRACT_SCRIPT
echo "[$CV] ok: image contract (PostgreSQL $POSTGRES_VERSION unchanged)"

# ---------------------------------------------------------------------------
# 2 + 3. Existing data from the base image, then the candidate image
# ---------------------------------------------------------------------------
cleanup() {
    docker volume rm -f "$TEST_VOLUME" > /dev/null 2>&1 || true
}
trap cleanup EXIT
docker volume create "$TEST_VOLUME" > /dev/null

# Shared helper evaluated in both containers.
read -r -d '' PG_HELPERS <<'HELPERS' || true
readonly pg_bin=/usr/lib/postgresql/$PG_MAJOR/bin
readonly data_dir=/var/lib/postgresql/kb08-pgvector/data
readonly socket_dir=/tmp/kb08-pgvector
readonly port=55432
psql_q() {
    "$pg_bin/psql" -h "$socket_dir" -p "$port" -U postgres -v ON_ERROR_STOP=1 -q "$@"
}
start_pg() {
    install -d -o postgres -g postgres "$socket_dir"
    su postgres -c "$pg_bin/pg_ctl -D $data_dir -o '-k $socket_dir -p $port' -w start" > /dev/null
    trap 'su postgres -c "$pg_bin/pg_ctl -D $data_dir -m fast -w stop" > /dev/null' EXIT
}
HELPERS

docker run --rm -i \
    --volume "$TEST_VOLUME:/var/lib/postgresql/kb08-pgvector" \
    --env PG_HELPERS="$PG_HELPERS" \
    --env PG_MAJOR="$PG_MAJOR" \
    --env OLD_VECTOR_VERSION="$OLD_VECTOR_VERSION" \
    --entrypoint bash \
    "$BASE_IMAGE" -seu <<'BASE_SCRIPT'
eval "$PG_HELPERS"
install -d -o postgres -g postgres "$(dirname "$data_dir")"
su postgres -c "$pg_bin/initdb --auth-local=trust --auth-host=reject -D $data_dir" > /dev/null
start_pg

psql_q <<'SQL'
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
[[ "$actual" == "$OLD_VECTOR_VERSION" ]] || { echo "base image created vector $actual, expected $OLD_VECTOR_VERSION" >&2; exit 1; }
BASE_SCRIPT
echo "[$CV] ok: created pgvector ${OLD_VECTOR_VERSION} data and indexes with the base image"

docker run --rm -i \
    --volume "$TEST_VOLUME:/var/lib/postgresql/kb08-pgvector" \
    --env PG_HELPERS="$PG_HELPERS" \
    --env PG_MAJOR="$PG_MAJOR" \
    --env CV="$CV" \
    --env OLD_VECTOR_VERSION="$OLD_VECTOR_VERSION" \
    --env PGVECTOR_VERSION="$PGVECTOR_VERSION" \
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
[[ "$actual" == "$OLD_VECTOR_VERSION" ]] || { echo "before update: vector $actual" >&2; exit 1; }

# New library with the old SQL definitions: this is the state right after the image switch.
check_index_queries
echo "[$CV] ok: ${OLD_VECTOR_VERSION} objects work with the ${PGVECTOR_VERSION} library"

psql_q -c "ALTER EXTENSION vector UPDATE"
actual=$(psql_q -tAc "SELECT extversion FROM pg_extension WHERE extname = 'vector'")
[[ "$actual" == "$PGVECTOR_VERSION" ]] || { echo "after update: vector $actual" >&2; exit 1; }
check_index_queries

rows=$(psql_q -tAc "SELECT count(*) FROM kb08_items WHERE payload = 'created-by-kb08-base-image'")
[[ "$rows" == 2000 ]] || { echo "expected 2000 rows, got $rows" >&2; exit 1; }

# Writes into the old indexes and a rebuild with the new version.
psql_q <<'SQL'
INSERT INTO kb08_items VALUES (100001, '[100,100,100]', 'written-after-update');
REINDEX INDEX kb08_items_hnsw;
REINDEX INDEX kb08_items_ivf;
SQL
hit=$(psql_q -tA -c "SET enable_seqscan = off; SELECT id FROM kb08_items ORDER BY embedding <-> '[100,100,100]' LIMIT 1")
[[ "$hit" == 100001 ]] || { echo "HNSW after insert+reindex returned $hit" >&2; exit 1; }
echo "[$CV] ok: ALTER EXTENSION vector UPDATE to ${PGVECTOR_VERSION} kept data and indexes"

# A new database gets the new version directly, with features added after 0.5.0.
psql_q -c "CREATE DATABASE kb08_fresh"
psql_q -d kb08_fresh -tA <<'SQL' > /tmp/fresh.out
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
[[ "${fresh[0]}" == "$PGVECTOR_VERSION" && "${fresh[-1]}" == t ]] \
    || { echo "fresh database check failed: ${fresh[*]}" >&2; exit 1; }
echo "[$CV] ok: CREATE EXTENSION vector gives ${PGVECTOR_VERSION} with halfvec/sparsevec/iterative scan"
CANDIDATE_SCRIPT

echo "[$CV] validated $CANDIDATE_IMAGE (postgresql-$SERVICE_VERSION, KubeBlocks $KB_VERSION, PostgreSQL $POSTGRES_VERSION) with pgvector $PGVECTOR_VERSION"
