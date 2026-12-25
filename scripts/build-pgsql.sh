#!/usr/bin/env bash
set -euo pipefail

# Build relocatable PostgreSQL 19 (+ optional pgvector) inside debian:bookworm
# Usage:
#   ./scripts/build-pgsql.sh amd64
#   ./scripts/build-pgsql.sh arm64
#   ./scripts/build-pgsql.sh all

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)"

TARGET="${1:-amd64}"
PG_VERSION="${PG_VERSION:-19.0}"
PG_SHA256="${PG_SHA256:-763a0da85d78278db309b7fdc63dc7f980b256507a97384f074a6c78dd6d926a}"
WITH_PGVECTOR="${WITH_PGVECTOR:-1}"
PGVECTOR_REF="${PGVECTOR_REF:-v1.0.0}"
PGVECTOR_SHA256="${PGVECTOR_SHA256:-}"

build_one() {
    local arch="$1"
    local docker_platform=""
    local out_dir=""

    case "$arch" in
        amd64|x86|x86_64)
            docker_platform="linux/amd64"
            out_dir="${ROOT_DIR}/build/pgsql-x86"
            ;;
        arm64|arm|aarch64)
            docker_platform="linux/arm64"
            out_dir="${ROOT_DIR}/build/pgsql-arm"
            ;;
        *)
            echo "Unsupported target architecture: ${arch} (use amd64, arm64, or all)" >&2
            exit 1
            ;;
    esac

    echo "==> Building PostgreSQL ${PG_VERSION} (pgvector=${WITH_PGVECTOR} ${PGVECTOR_REF}) for ${docker_platform}..."
    rm -rf "$out_dir"
    mkdir -p "$out_dir"

    local cache_args=()
    if [ "${USE_GHA_CACHE:-0}" = "1" ]; then
        local scope="${GHA_CACHE_SCOPE:-pgsql-${arch}}"
        cache_args+=(--cache-from "type=gha,scope=${scope}")
        cache_args+=(--cache-to "type=gha,mode=max,scope=${scope}")
    fi

    docker buildx build \
        --platform "$docker_platform" \
        --target export \
        "${cache_args[@]}" \
        --build-arg "PG_VERSION=${PG_VERSION}" \
        --build-arg "PG_SHA256=${PG_SHA256}" \
        --build-arg "WITH_PGVECTOR=${WITH_PGVECTOR}" \
        --build-arg "PGVECTOR_REF=${PGVECTOR_REF}" \
        --build-arg "PGVECTOR_SHA256=${PGVECTOR_SHA256}" \
        --output "type=local,dest=${out_dir}" \
        -f "${ROOT_DIR}/docker/Dockerfile.pgsql" \
        "${ROOT_DIR}"

    rm -f "${out_dir}/pgsql/.smoke_ok"

    echo "==> Verifying binary layout and glibc ABI for ${docker_platform}..."
    "${SCRIPT_DIR}/verify-binaries.sh" "${out_dir}/pgsql" "$arch"
    echo "==> Ready: ${out_dir}/pgsql"
}

if [ "$TARGET" = "all" ]; then
    build_one amd64
    build_one arm64
else
    build_one "$TARGET"
fi
