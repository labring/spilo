#!/usr/bin/env bash
#
# Build (and optionally test) the KubeBlocks 0.8 and 0.9 pgvector images described in versions.tsv.
#
#   build.sh                     build every CV as local/spilo-kb08-pgvector:<cv>
#   build.sh 14.8.0 16.4.0       build only these CVs
#   build.sh 14.8.0-kb09         build the KubeBlocks 0.9 image of 14.8.0
#   build.sh --test [cv ...]     build, then run test.sh against each image
#   build.sh --list              print the CVs, one per line
#   build.sh --list-json         print the CVs as a JSON array (release workflow matrix)
#   build.sh --env <cv>          print the CV's values as KEY=VALUE lines
#   build.sh --pgvector-version  print the pgvector version these images carry

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly HERE
readonly VERSIONS="$HERE/versions.tsv"
readonly PGVECTOR_VERSION=0.8.7
readonly PLATFORM="${PLATFORM:-linux/amd64}"
readonly LOCAL_IMAGE="${LOCAL_IMAGE:-local/spilo-kb08-pgvector}"

list_cvs() {
    awk -F'\t' '!/^#/ && NF {print $1}' "$VERSIONS"
}

print_env() {
    local cv=$1 row
    row=$(awk -F'\t' -v cv="$cv" '!/^#/ && $1 == cv' "$VERSIONS")
    if [[ -z "$row" ]]; then
        echo "unknown CV '$cv'; known: $(list_cvs | paste -sd' ' -)" >&2
        return 1
    fi
    IFS=$'\t' read -r cv kb_version pg_major base_image postgres_package libpq_package postgres_version old_vector <<< "$row"
    cat <<EOF
CV=$cv
KB_VERSION=$kb_version
SERVICE_VERSION=${cv%-kb09}
PG_MAJOR=$pg_major
BASE_IMAGE=$base_image
POSTGRES_PACKAGE_VERSION=$postgres_package
LIBPQ_PACKAGE_VERSION=$libpq_package
POSTGRES_VERSION=$postgres_version
OLD_VECTOR_VERSION=$old_vector
PGVECTOR_VERSION=$PGVECTOR_VERSION
IMAGE_VERSION=$cv-pgvector-v$PGVECTOR_VERSION
EOF
}

build_one() {
    local cv=$1 env
    env=$(print_env "$cv")
    local -a args=()
    local line
    while IFS= read -r line; do
        case "${line%%=*}" in
            OLD_VECTOR_VERSION) ;;
            *) args+=(--build-arg "$line") ;;
        esac
    done <<< "$env"
    echo "==> building $LOCAL_IMAGE:$cv ($PLATFORM)"
    docker buildx build --platform "$PLATFORM" --load "${args[@]}" \
        -f "$HERE/Dockerfile" -t "$LOCAL_IMAGE:$cv" "$HERE"
}

case "${1:-}" in
    --list) list_cvs; exit 0 ;;
    --list-json) list_cvs | jq -Rnc '[inputs]'; exit 0 ;;
    --env) print_env "${2:?usage: $0 --env <cv>}"; exit 0 ;;
    --pgvector-version) echo "$PGVECTOR_VERSION"; exit 0 ;;
esac

run_tests=false
if [[ "${1:-}" == --test ]]; then
    run_tests=true
    shift
fi

cvs=("$@")
if [[ ${#cvs[@]} -eq 0 ]]; then
    mapfile -t cvs < <(list_cvs)
fi

for cv in "${cvs[@]}"; do
    build_one "$cv"
done

if $run_tests; then
    for cv in "${cvs[@]}"; do
        echo "==> testing $LOCAL_IMAGE:$cv"
        DOCKER_DEFAULT_PLATFORM="$PLATFORM" EXPECTED_ARCHITECTURE="${PLATFORM#linux/}" CV="$cv" SPILO_TEST_IMAGE="$LOCAL_IMAGE:$cv" "$HERE/test.sh"
    done
fi
