#!/usr/bin/env bash

set -euo pipefail

readonly IMAGE="${SPILO_TEST_IMAGE:-${1:-}}"
readonly ETCD_IMAGE="${SPILO_ETCD_TEST_IMAGE:-$IMAGE}"
readonly TEST_ID="${RANDOM}-$$"
readonly NETWORK="spilo-smoke-network-${TEST_ID}"
readonly ETCD_CONTAINER="spilo-smoke-etcd-${TEST_ID}"
readonly SPILO_CONTAINER="spilo-smoke-db-${TEST_ID}"
readonly VAULT_TEST_KEY=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f

if [[ -z "$IMAGE" ]]; then
    echo "usage: SPILO_TEST_IMAGE=<image> $0" >&2
    exit 2
fi

if ! docker info > /dev/null 2>&1; then
    echo "docker daemon is not available" >&2
    exit 2
fi

cleanup() {
    docker rm -f "$SPILO_CONTAINER" "$ETCD_CONTAINER" > /dev/null 2>&1 || true
    docker network rm "$NETWORK" > /dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create "$NETWORK" > /dev/null
docker run -d \
    --name "$ETCD_CONTAINER" \
    --hostname etcd \
    --network "$NETWORK" \
    --entrypoint sh \
    "$ETCD_IMAGE" -c \
    'exec etcd \
        --name etcd1 \
        --data-dir /tmp/etcd \
        --quota-backend-bytes 134217728 \
        --listen-client-urls http://0.0.0.0:2379 \
        --advertise-client-urls http://etcd:2379' \
    > /dev/null

etcd_healthy=false
for _ in $(seq 1 30); do
    if docker exec "$ETCD_CONTAINER" curl -fsS http://127.0.0.1:2379/health > /dev/null 2>&1; then
        etcd_healthy=true
        break
    fi
    sleep 1
done
if [[ "$etcd_healthy" != true ]]; then
    docker logs "$ETCD_CONTAINER" >&2
    exit 1
fi

docker run -d \
    --name "$SPILO_CONTAINER" \
    --hostname spilo \
    --network "$NETWORK" \
    --env SPILO_PROVIDER=local \
    --env ETCD3_HOST=etcd:2379 \
    --env ETCDCTL_ENDPOINTS=http://etcd:2379 \
    --env SCOPE=spilo-smoke \
    --env PGVERSION=14 \
    --env VAULT_ROOT_KEY="$VAULT_TEST_KEY" \
    "$IMAGE" \
    > /dev/null

leader_ready=false
for _ in $(seq 1 90); do
    if docker exec "$SPILO_CONTAINER" su postgres -c "patronictl list -f tsv" 2> /dev/null \
        | awk '$4 == "Leader" && $5 == "running" { found=1 } END { exit !found }'; then
        leader_ready=true
        break
    fi
    if [[ "$(docker inspect -f '{{.State.Running}}' "$SPILO_CONTAINER")" != true ]]; then
        docker logs "$SPILO_CONTAINER" >&2
        exit 1
    fi
    sleep 2
done
if [[ "$leader_ready" != true ]]; then
    docker logs "$SPILO_CONTAINER" >&2
    exit 1
fi

actual_version_num=$(docker exec "$SPILO_CONTAINER" su postgres -c \
    "/usr/lib/postgresql/14/bin/psql -tAc 'SHOW server_version_num'" | tr -d '[:space:]')
if [[ "$actual_version_num" != 140016 ]]; then
    echo "expected PostgreSQL server_version_num 140016, got $actual_version_num" >&2
    exit 1
fi

docker exec "$SPILO_CONTAINER" bash -ceu '
key_file=/run/secrets/pgsodium/vault-root-key
test "$(stat -c %a "$key_file")" = 400
test "$(stat -c %U:%G "$key_file")" = postgres:postgres
test "$(wc -c < "$key_file")" = 64
! tr "\0" "\n" < /proc/1/environ | grep -q "^VAULT_ROOT_KEY="
! tr "\0" "\n" < /proc/1/environ | grep -q "^VAULT_ROOT_KEY_FILE="
su postgres -c "test -r /run/certs/server.crt"
'

echo "validated Spilo/Patroni bootstrap with PostgreSQL 14.16 in the 14.8.0 CV lineage for $IMAGE"
