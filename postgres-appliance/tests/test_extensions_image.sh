#!/usr/bin/env bash

set -euo pipefail

readonly IMAGE="${SPILO_TEST_IMAGE:-${1:-}}"
readonly EXPECTED_ARCHITECTURE="${EXPECTED_ARCHITECTURE:-amd64}"
readonly EXPECTED_BASE_IMAGE="${EXPECTED_BASE_IMAGE:-docker.io/wallykk/spilo:14.8.0-pgvector-v0.8.0@sha256:0f9b27aebb1d6c45eb90374f548708aca36b8998b3d5996b41701dfd02f8aab5}"
readonly EXPECTED_IMAGE_VERSION="${EXPECTED_IMAGE_VERSION:-14.8.0-pgvector0.8-pgbigm1.2-pgsearch0.20.11-cron-http-pgcrypto-wrappers-vault-pgmq-v1}"
readonly EXPECTED_POSTGRES_VERSION="${EXPECTED_POSTGRES_VERSION:-14.16}"
readonly EXPECTED_POSTGRES_PACKAGE_VERSION="${EXPECTED_POSTGRES_PACKAGE_VERSION:-14.16-1.pgdg22.04+1}"
readonly EXPECTED_EXTENSIONS="${EXPECTED_EXTENSIONS:-vector=0.8.0,pg_bigm=1.2,http=1.7,wrappers=0.5.4,supabase_vault=0.3.1,pgmq=1.11.1,pg_search=0.20.11,pg_cron=1.6,pgcrypto=1.3}"
readonly EXPECTED_PG_SEARCH_SOURCE_COMMIT="${EXPECTED_PG_SEARCH_SOURCE_COMMIT:-cd1ba46a116c5a98bd6fe9ae370a2f260aee1394}"
readonly EXPECTED_PG_SEARCH_SOURCE_SHA256="${EXPECTED_PG_SEARCH_SOURCE_SHA256:-8225e3beca24055bba73d4754a1399998f0a2dae563d158092c9ab06a4671cf2}"

if [[ -z "$IMAGE" ]]; then
    echo "usage: SPILO_TEST_IMAGE=<image> $0" >&2
    exit 2
fi

if ! docker info > /dev/null 2>&1; then
    echo "docker daemon is not available" >&2
    exit 2
fi

actual_architecture=$(docker image inspect --format '{{ .Architecture }}' "$IMAGE")
if [[ "$actual_architecture" != "$EXPECTED_ARCHITECTURE" ]]; then
    echo "expected image architecture $EXPECTED_ARCHITECTURE, got ${actual_architecture:-unknown}" >&2
    exit 1
fi

actual_base_image=$(docker image inspect --format \
    '{{ index .Config.Labels "org.opencontainers.image.base.name" }}' "$IMAGE")
if [[ "$actual_base_image" != "$EXPECTED_BASE_IMAGE" ]]; then
    echo "expected base image $EXPECTED_BASE_IMAGE, got ${actual_base_image:-unknown}" >&2
    exit 1
fi

actual_image_version=$(docker image inspect --format \
    '{{ index .Config.Labels "org.opencontainers.image.version" }}' "$IMAGE")
if [[ "$actual_image_version" != "$EXPECTED_IMAGE_VERSION" ]]; then
    echo "expected image version $EXPECTED_IMAGE_VERSION, got ${actual_image_version:-unknown}" >&2
    exit 1
fi

actual_cmd=$(docker image inspect --format '{{ json .Config.Cmd }}' "$IMAGE")
expected_cmd='["/bin/sh","/launch.sh","init"]'
if [[ "$actual_cmd" != "$expected_cmd" ]]; then
    echo "expected image command $expected_cmd, got ${actual_cmd:-unknown}" >&2
    exit 1
fi

docker run --rm -i \
    --env EXPECTED_POSTGRES_VERSION="$EXPECTED_POSTGRES_VERSION" \
    --env EXPECTED_POSTGRES_PACKAGE_VERSION="$EXPECTED_POSTGRES_PACKAGE_VERSION" \
    --env EXPECTED_EXTENSIONS="$EXPECTED_EXTENSIONS" \
    --env EXPECTED_PG_SEARCH_SOURCE_COMMIT="$EXPECTED_PG_SEARCH_SOURCE_COMMIT" \
    --env EXPECTED_PG_SEARCH_SOURCE_SHA256="$EXPECTED_PG_SEARCH_SOURCE_SHA256" \
    --entrypoint bash \
    "$IMAGE" -seu <<'CONTAINER_SCRIPT'
actual_postgres_version=$(/usr/lib/postgresql/14/bin/postgres --version | awk '{print $3}')
if [[ "$actual_postgres_version" != "$EXPECTED_POSTGRES_VERSION" ]]; then
    echo "expected PostgreSQL $EXPECTED_POSTGRES_VERSION, got $actual_postgres_version" >&2
    exit 1
fi

actual_postgres_package_version=$(dpkg-query -W -f='${Version}' postgresql-14)
if [[ "$actual_postgres_package_version" != "$EXPECTED_POSTGRES_PACKAGE_VERSION" ]]; then
    echo "expected postgresql-14 package $EXPECTED_POSTGRES_PACKAGE_VERSION, got $actual_postgres_package_version" >&2
    exit 1
fi

require_readable() {
    if [[ ! -r "$1" ]]; then
        echo "required file is missing or unreadable: $1" >&2
        exit 1
    fi
}

if [[ ! -x /launch-spilo.sh ]]; then
    echo "original Spilo launcher is missing or not executable: /launch-spilo.sh" >&2
    exit 1
fi
grep -q 'exec /bin/sh /launch-spilo.sh' /launch.sh

IFS=',' read -r -a extension_specs <<< "$EXPECTED_EXTENSIONS"
for extension_spec in "${extension_specs[@]}"; do
    extension=${extension_spec%%=*}
    expected_version=${extension_spec#*=}

    if [[ ! "$extension" =~ ^[a-zA-Z0-9_]+$ || -z "$expected_version" || "$expected_version" == "$extension_spec" ]]; then
        echo "invalid extension specification: $extension_spec" >&2
        exit 2
    fi

    control_file="/usr/share/postgresql/14/extension/${extension}.control"
    if [[ ! -r "$control_file" ]]; then
        echo "extension control file is missing: $control_file" >&2
        exit 1
    fi
    actual_version=$(sed -n "s/^default_version[[:space:]]*=[[:space:]]*['\"]\([^'\"]*\)['\"].*/\1/p" "$control_file")

    if [[ "$actual_version" != "$expected_version" ]]; then
        echo "expected $extension $expected_version, got ${actual_version:-unknown}" >&2
        exit 1
    fi
done

for library in \
    /usr/lib/postgresql/14/lib/vector.so \
    /usr/lib/postgresql/14/lib/pg_bigm.so \
    /usr/lib/postgresql/14/lib/http.so \
    /usr/lib/postgresql/14/lib/supabase_vault.so \
    /usr/lib/postgresql/14/lib/pg_search.so \
    /usr/lib/postgresql/14/lib/wrappers-0.5.4.so; do
    require_readable "$library"
    if ldd "$library" | grep -q 'not found'; then
        echo "runtime dependency is missing for $library" >&2
        ldd "$library" >&2
        exit 1
    fi
done

pg_search_doc_dir=/usr/share/doc/postgresql-14-pg-search
pg_search_source_archive="${pg_search_doc_dir}/source/paradedb-0.20.11.tar.gz"
require_readable "${pg_search_doc_dir}/LICENSE"
require_readable "$pg_search_source_archive"
require_readable "${pg_search_doc_dir}/source/SOURCE_COMMIT"
grep -q 'GNU AFFERO GENERAL PUBLIC LICENSE' "${pg_search_doc_dir}/LICENSE"
echo "${EXPECTED_PG_SEARCH_SOURCE_SHA256}  ${pg_search_source_archive}" | sha256sum -c -
test "$(cat "${pg_search_doc_dir}/source/SOURCE_COMMIT")" = "$EXPECTED_PG_SEARCH_SOURCE_COMMIT"

key_provider=/usr/share/postgresql/14/extension/pgsodium_getkey
if "$key_provider" > /dev/null 2>&1; then
    echo "Vault key provider must fail when no key is configured" >&2
    exit 1
fi
if VAULT_ROOT_KEY=not-a-valid-key "$key_provider" > /dev/null 2>&1; then
    echo "Vault key provider must reject invalid keys" >&2
    exit 1
fi
expected_key=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
actual_key=$(VAULT_ROOT_KEY="$expected_key" "$key_provider")
test "$actual_key" = "$expected_key"

default_key_file=/run/secrets/pgsodium/vault-root-key
install -d -m 0700 "$(dirname "$default_key_file")"
printf '%s' "$expected_key" > "$default_key_file"
actual_key=$(env -u VAULT_ROOT_KEY -u VAULT_ROOT_KEY_FILE "$key_provider")
test "$actual_key" = "$expected_key"
CONTAINER_SCRIPT

echo "validated $IMAGE: PostgreSQL $EXPECTED_POSTGRES_VERSION, extensions $EXPECTED_EXTENSIONS"
