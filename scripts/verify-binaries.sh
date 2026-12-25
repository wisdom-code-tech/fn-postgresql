#!/usr/bin/env bash
set -euo pipefail

# Verify architecture, RPATH/RUNPATH, shared library closure, and GLIBC <= 2.36 ceiling.
# Runs checks inside a clean debian:bookworm-slim container so it works cleanly on macOS hosts too.
# Usage: ./scripts/verify-binaries.sh <path-to-pgsql-dir> <amd64|arm64|x86|arm>

PGSQL_DIR="${1:?Usage: verify-binaries.sh <pgsql-dir> <amd64|arm64>}"
ARCH="${2:?Usage: verify-binaries.sh <pgsql-dir> <amd64|arm64>}"

case "$ARCH" in
    amd64|x86|x86_64)
        DOCKER_PLATFORM="linux/amd64"
        EXPECT_FILE="x86-64"
        ;;
    arm64|arm|aarch64)
        DOCKER_PLATFORM="linux/arm64"
        EXPECT_FILE="aarch64"
        ;;
    *)
        echo "Unsupported arch: ${ARCH}" >&2
        exit 1
        ;;
esac

if [ ! -d "$PGSQL_DIR" ]; then
    echo "Directory not found: ${PGSQL_DIR}" >&2
    exit 1
fi

ABS_DIR="$(CDPATH= cd -- "$PGSQL_DIR" && pwd)"

docker run --rm \
    --platform "$DOCKER_PLATFORM" \
    -v "${ABS_DIR}:/check/pgsql:ro" \
    -e "EXPECT_FILE=${EXPECT_FILE}" \
    debian:bookworm-slim \
    sh -eu -c '
        # Minimal ELF/ABI inspection tools
        apt-get update >/dev/null
        apt-get install -y --no-install-recommends file binutils >/dev/null 2>&1

        PG=/check/pgsql
        for req in bin/postgres bin/initdb bin/pg_ctl bin/pg_isready bin/psql lib/plpgsql.so lib/pg_stat_statements.so share/postgres.bki; do
            if [ ! -e "${PG}/${req}" ]; then
                echo "MISSING required artifact: ${req}" >&2
                exit 1
            fi
        done

        info="$(file -b "${PG}/bin/postgres")"
        echo "postgres: ${info}"
        echo "$info" | grep -qi "$EXPECT_FILE" || {
            echo "Architecture mismatch: expected ${EXPECT_FILE}, got: ${info}" >&2
            exit 1
        }

        rpath="$(readelf -d "${PG}/bin/postgres" | grep -E "RPATH|RUNPATH" || true)"
        echo "RPATH/RUNPATH: ${rpath}"
        echo "$rpath" | grep -q "\$ORIGIN/../lib" || {
            echo "Expected \$ORIGIN/../lib in postgres RPATH/RUNPATH" >&2
            exit 1
        }

        echo "Checking ldd on bin/* and lib/*.so* ..."
        missing=0
        for f in "${PG}"/bin/* "${PG}"/lib/*.so*; do
            [ -f "$f" ] && [ ! -L "$f" ] || continue
            file -b "$f" | grep -q "ELF" || continue
            if ldd "$f" 2>&1 | grep -q "not found"; then
                echo "MISSING SHARED LIB in $f:" >&2
                ldd "$f" | grep "not found" >&2
                missing=1
            fi
        done
        if [ "$missing" -ne 0 ]; then
            exit 1
        fi

        echo "Checking max GLIBC symbol version <= 2.36 ..."
        max_glibc="$(
            for f in "${PG}"/bin/* "${PG}"/lib/*.so*; do
                [ -f "$f" ] && [ ! -L "$f" ] || continue
                file -b "$f" | grep -q "ELF" || continue
                readelf -V "$f" 2>/dev/null | grep -oE "GLIBC_[0-9]+\.[0-9]+(\.[0-9]+)?" || true
            done | sort -uV | tail -n 1
        )"
        echo "Max GLIBC symbol: ${max_glibc:-none}"
        if [ -n "$max_glibc" ]; then
            ver="${max_glibc#GLIBC_}"
            major="${ver%%.*}"
            rest="${ver#*.}"
            minor="${rest%%.*}"
            if [ "$major" -gt 2 ] || { [ "$major" -eq 2 ] && [ "$minor" -gt 36 ]; }; then
                echo "GLIBC version ${max_glibc} exceeds fnOS Debian 12 baseline (2.36)!" >&2
                exit 1
            fi
        fi

        if [ -f "${PG}/lib/vector.so" ] && [ -f "${PG}/share/extension/vector.control" ]; then
            echo "Extension check: pgvector present."
        else
            echo "Extension check: pgvector NOT present."
        fi
        echo "Binary verification PASSED."
    '
