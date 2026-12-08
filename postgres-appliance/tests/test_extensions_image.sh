#!/usr/bin/env bash

set -euo pipefail

readonly IMAGE="${SPILO_TEST_IMAGE:-${1:-}}"
readonly EXPECTED_IMAGE_VERSION="${EXPECTED_IMAGE_VERSION:-16.4.0-pgvector0.8-pgbigm1.2-pgsearch0.24.3-cron-http-pgcrypto-wrappers-vault-pgmq-v1}"
readonly EXPECTED_POSTGRES_VERSION="${EXPECTED_POSTGRES_VERSION:-16.4}"
readonly EXPECTED_EXTENSIONS="${EXPECTED_EXTENSIONS:-vector=0.8.7,pg_bigm=1.2,http=1.7,wrappers=0.5.4,supabase_vault=0.3.1,pgmq=1.11.1,pg_search=0.24.3,pg_cron=1.6,pgcrypto=1.3}"
readonly EXPECTED_PG_SEARCH_SOURCE_SHA256="${EXPECTED_PG_SEARCH_SOURCE_SHA256:-bde33cc1958735c4d5311f45be2ae901b6a4cadbc5ce6dcc9da57987acfb8582}"

if [[ -z "$IMAGE" ]]; then
    echo "usage: SPILO_TEST_IMAGE=<image> $0" >&2
    exit 2
fi

if ! docker info > /dev/null 2>&1; then
    echo "docker daemon is not available" >&2
    exit 2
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
    --env EXPECTED_EXTENSIONS="$EXPECTED_EXTENSIONS" \
    --env EXPECTED_PG_SEARCH_SOURCE_SHA256="$EXPECTED_PG_SEARCH_SOURCE_SHA256" \
    --entrypoint bash \
    "$IMAGE" -seu <<'CONTAINER_SCRIPT'
actual_postgres_version=$(/usr/lib/postgresql/16/bin/postgres --version | awk '{print $3}')
if [[ "$actual_postgres_version" != "$EXPECTED_POSTGRES_VERSION" ]]; then
    echo "expected PostgreSQL $EXPECTED_POSTGRES_VERSION, got $actual_postgres_version" >&2
    exit 1
fi

test -x /launch-spilo.sh
grep -q 'exec /bin/sh /launch-spilo.sh' /launch.sh

IFS=',' read -r -a extension_specs <<< "$EXPECTED_EXTENSIONS"
for extension_spec in "${extension_specs[@]}"; do
    extension=${extension_spec%%=*}
    expected_version=${extension_spec#*=}

    if [[ ! "$extension" =~ ^[a-zA-Z0-9_]+$ || -z "$expected_version" || "$expected_version" == "$extension_spec" ]]; then
        echo "invalid extension specification: $extension_spec" >&2
        exit 2
    fi

    control_file="/usr/share/postgresql/16/extension/${extension}.control"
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

pg_search_doc_dir=/usr/share/doc/postgresql-16-pg-search
pg_search_source_archive="${pg_search_doc_dir}/source/paradedb-0.24.3.tar.gz"
test -r "${pg_search_doc_dir}/LICENSE"
test -r "${pg_search_doc_dir}/copyright"
grep -q 'GNU AFFERO GENERAL PUBLIC LICENSE' "${pg_search_doc_dir}/LICENSE"
grep -q 'License: AGPL-3.0-or-later' "${pg_search_doc_dir}/copyright"
echo "${EXPECTED_PG_SEARCH_SOURCE_SHA256}  ${pg_search_source_archive}" | sha256sum -c -

key_provider=/usr/share/postgresql/16/extension/pgsodium_getkey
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
