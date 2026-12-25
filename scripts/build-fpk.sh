#!/usr/bin/env bash
set -euo pipefail

# Assemble per-architecture staging directory and build .fpk with fnpack.
# Usage:
#   ./scripts/build-fpk.sh x86 [--nosign]
#   ./scripts/build-fpk.sh arm [--nosign]
#   ./scripts/build-fpk.sh all [--nosign]
# Optional env:
#   APP_VERSION=19.0.0-3  Override version= in the staged manifest without modifying git files.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)"

TARGET="${1:-}"
SIGN_FLAG="${2:-}"
APP_VERSION="${APP_VERSION:-}"

if [ -n "$APP_VERSION" ]; then
    if ! printf '%s' "$APP_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)*$'; then
        echo "Invalid APP_VERSION: '${APP_VERSION}' (expected e.g. 19.0.0 or 19.0.0-3)" >&2
        exit 1
    fi
fi

if [ -z "$TARGET" ]; then
    echo "Usage: $0 <x86|arm|all> [--nosign]" >&2
    exit 1
fi

if ! command -v fnpack >/dev/null 2>&1; then
    echo "fnpack not found in PATH. Download fnpack from https://developer.fnnas.com/docs/cli/fnpack/" >&2
    exit 1
fi

if [ -n "$SIGN_FLAG" ] && [ "$SIGN_FLAG" != "--nosign" ]; then
    echo "Unknown flag: ${SIGN_FLAG} (only --nosign is supported)" >&2
    exit 1
fi

build_one() {
    local arch="$1"
    local pg_src=""

    case "$arch" in
        x86) pg_src="${ROOT_DIR}/build/pgsql-x86/pgsql" ;;
        arm) pg_src="${ROOT_DIR}/build/pgsql-arm/pgsql" ;;
        *)
            echo "Unsupported fnOS platform: ${arch} (expected x86 or arm)" >&2
            exit 1
            ;;
    esac

    if [ ! -d "$pg_src" ]; then
        echo "Built PostgreSQL payload not found at ${pg_src}. Run ./scripts/build-pgsql.sh ${arch} first." >&2
        exit 1
    fi

    local stage="${ROOT_DIR}/build/pkg-${arch}"
    local dist="${ROOT_DIR}/dist"
    rm -rf "$stage"
    mkdir -p "$stage" "$dist"

    cp "${ROOT_DIR}/manifest" "${stage}/manifest"
    cp "${ROOT_DIR}/ICON.PNG" "${stage}/ICON.PNG"
    cp "${ROOT_DIR}/ICON_256.PNG" "${stage}/ICON_256.PNG"
    cp -R "${ROOT_DIR}/config" "${stage}/config"
    cp -R "${ROOT_DIR}/wizard" "${stage}/wizard"
    cp -R "${ROOT_DIR}/cmd" "${stage}/cmd"
    mkdir -p "${stage}/app"
    cp -R "${ROOT_DIR}/app/bin" "${stage}/app/bin"
    cp -R "${ROOT_DIR}/app/templates" "${stage}/app/templates"
    cp -R "$pg_src" "${stage}/app/pgsql"

    # Set target platform (and optional APP_VERSION) in staged manifest
    awk -v plat="$arch" -v app_ver="$APP_VERSION" '
        BEGIN { plat_done = 0; ver_done = 0 }
        /^platform=/ { print "platform=" plat; plat_done = 1; next }
        /^version=/ && app_ver != "" { print "version=" app_ver; ver_done = 1; next }
        { print }
        END {
            if (!plat_done) print "platform=" plat
            if (app_ver != "" && !ver_done) print "version=" app_ver
        }
    ' "${stage}/manifest" > "${stage}/manifest.tmp"
    mv "${stage}/manifest.tmp" "${stage}/manifest"

    chmod +x "${stage}/cmd/"* "${stage}/app/bin/"*

    echo "==> Building .fpk for platform=${arch}..."
    (
        cd "$stage"
        if [ "$SIGN_FLAG" = "--nosign" ]; then
            fnpack build --nosign
        else
            fnpack build
        fi
    )

    local built_fpk
    built_fpk="$(find "$stage" -maxdepth 1 -name '*.fpk' | head -n 1)"
    if [ -z "$built_fpk" ]; then
        echo "fnpack did not produce an .fpk file in ${stage}" >&2
        exit 1
    fi

    local ver
    ver="$(awk -F= '/^version=/ {print $2; exit}' "${stage}/manifest")"
    local out_fpk="${dist}/fn-postgresql-${ver}-${arch}.fpk"
    mv -f "$built_fpk" "$out_fpk"
    echo "==> Built: ${out_fpk}"
}

if [ "$TARGET" = "all" ]; then
    build_one x86
    build_one arm
else
    build_one "$TARGET"
fi
