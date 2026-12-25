# syntax=docker/dockerfile:1
FROM debian:bookworm AS builder

ARG PG_VERSION=19.0
ARG PG_SHA256=763a0da85d78278db309b7fdc63dc7f980b256507a97384f074a6c78dd6d926a
ARG WITH_PGVECTOR=1
ARG PGVECTOR_REF=v1.0.0
ARG PGVECTOR_SHA256=

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    pkg-config \
    bison \
    flex \
    perl \
    python3 \
    ca-certificates \
    curl \
    git \
    patchelf \
    file \
    binutils \
    libssl-dev \
    libicu-dev \
    libxml2-dev \
    liblz4-dev \
    libzstd-dev \
    libreadline-dev \
    zlib1g-dev \
    uuid-dev \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /src

RUN curl -fsSL -o "postgresql-${PG_VERSION}.tar.gz" \
        "https://ftp.postgresql.org/pub/source/v${PG_VERSION}/postgresql-${PG_VERSION}.tar.gz" \
 && echo "${PG_SHA256}  postgresql-${PG_VERSION}.tar.gz" | sha256sum -c - \
 && tar -xzf "postgresql-${PG_VERSION}.tar.gz" \
 && mv "postgresql-${PG_VERSION}" postgresql

WORKDIR /src/postgresql

# --disable-rpath + LD_RUN_PATH='$ORIGIN/../lib' produces a relocatable suite.
RUN LD_RUN_PATH='$ORIGIN/../lib' ./configure \
        --prefix=/opt/pgsql \
        --disable-rpath \
        --with-openssl \
        --with-icu \
        --with-libxml \
        --with-lz4 \
        --with-zstd \
        --with-uuid=e2fs \
        --with-readline \
        --with-zlib \
 && make -j"$(nproc)" world-bin \
 && make install-world-bin

# Optional third-party extension: pgvector (OPTFLAGS="" avoids -march=native SIGILL on older NAS CPUs).
RUN if [ "${WITH_PGVECTOR}" = "1" ]; then \
        set -eu; \
        if [ -n "${PGVECTOR_SHA256}" ]; then \
            curl -fsSL -o /src/pgvector.tar.gz \
                "https://github.com/pgvector/pgvector/archive/refs/tags/${PGVECTOR_REF}.tar.gz"; \
            echo "${PGVECTOR_SHA256}  /src/pgvector.tar.gz" | sha256sum -c -; \
            mkdir -p /src/pgvector; \
            tar -xzf /src/pgvector.tar.gz --strip-components=1 -C /src/pgvector; \
        else \
            git clone --depth 1 --branch "${PGVECTOR_REF}" \
                https://github.com/pgvector/pgvector.git /src/pgvector; \
        fi; \
        make -C /src/pgvector -j"$(nproc)" OPTFLAGS="" USE_PGXS=1 PG_CONFIG=/opt/pgsql/bin/pg_config; \
        make -C /src/pgvector install USE_PGXS=1 PG_CONFIG=/opt/pgsql/bin/pg_config; \
    fi

# Bundle non-glibc runtime shared libraries (recursive closure) into /opt/pgsql/lib
# so the package stays resilient against host library upgrades.
RUN python3 - <<'PY'
import os, re, shutil, subprocess

pg_root = "/opt/pgsql"
bin_dir = os.path.join(pg_root, "bin")
lib_dir = os.path.join(pg_root, "lib")

# Core glibc / loader libraries stay provided by the host (fnOS Debian 12 glibc 2.36).
skip_prefixes = (
    "libc.so.",
    "libm.so.",
    "libpthread.so.",
    "libdl.so.",
    "librt.so.",
    "libresolv.so.",
    "libutil.so.",
    "libnsl.so.",
    "libnss_",
    "libanl.so.",
    "libcrypt.so.",
    "ld-linux",
    "linux-vdso",
    "linux-gate",
)

def is_elf(path):
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    with open(path, "rb") as f:
        return f.read(4) == b"\x7fELF"

def ldd_deps(path):
    res = subprocess.run(["ldd", path], capture_output=True, text=True)
    deps = []
    for line in res.stdout.splitlines():
        m = re.search(r"=>\s+(/\S+)", line)
        if m:
            deps.append(m.group(1))
    return deps

queue = []
for d in (bin_dir, lib_dir):
    for root, _, files in os.walk(d):
        for name in files:
            p = os.path.join(root, name)
            if is_elf(p):
                queue.append(p)

seen = set(os.path.realpath(p) for p in queue)
copied = 0
while queue:
    cur = queue.pop()
    for dep in ldd_deps(cur):
        base = os.path.basename(dep)
        if base.startswith(skip_prefixes):
            continue
        real = os.path.realpath(dep)
        if real.startswith(pg_root + "/") or real in seen:
            continue
        dest = os.path.join(lib_dir, base)
        if not os.path.exists(dest):
            shutil.copy2(real, dest)
            copied += 1
        seen.add(real)
        if is_elf(dest):
            queue.append(dest)

print(f"Bundled {copied} runtime shared libraries into {lib_dir}")
PY

# Patch RPATH to relative tokens for full relocatability:
# - bin/* -> $ORIGIN/../lib
# - lib/*.so* -> $ORIGIN
RUN set -eu; \
    for f in /opt/pgsql/bin/*; do \
        if [ -f "$f" ] && [ ! -L "$f" ] && file -b "$f" | grep -q "ELF"; then \
            patchelf --set-rpath '$ORIGIN/../lib' "$f"; \
        fi; \
    done; \
    for f in /opt/pgsql/lib/*.so*; do \
        if [ -f "$f" ] && [ ! -L "$f" ] && file -b "$f" | grep -q "ELF"; then \
            patchelf --set-rpath '$ORIGIN' "$f"; \
        fi; \
    done

# Prune build-time/non-essential files to keep .fpk compact while keeping all DB & upgrade tools.
RUN set -eu; \
    rm -rf /opt/pgsql/include \
           /opt/pgsql/doc \
           /opt/pgsql/man \
           /opt/pgsql/lib/pgxs \
           /opt/pgsql/lib/pkgconfig \
           /opt/pgsql/lib/bitcode; \
    find /opt/pgsql/lib -maxdepth 1 -name '*.a' -delete; \
    for tool in ecpg pgbench oid2name vacuumlo pg_test_fsync pg_test_timing; do \
        rm -f "/opt/pgsql/bin/${tool}"; \
    done; \
    if [ -d /opt/pgsql/share/locale ]; then \
        find /opt/pgsql/share/locale -mindepth 1 -maxdepth 1 -type d \
            ! -name 'zh_CN' ! -name 'en*' -exec rm -rf {} +; \
    fi; \
    find /opt/pgsql/bin /opt/pgsql/lib -type f ! -name '*.so*' -perm /111 \
        -exec sh -c 'file -b "$1" | grep -q ELF && strip --strip-unneeded "$1" || true' _ {} \;; \
    find /opt/pgsql/lib -maxdepth 1 -type f -name '*.so*' \
        -exec sh -c 'file -b "$1" | grep -q ELF && strip --strip-unneeded "$1" || true' _ {} \;

# Smoke test in a clean debian:bookworm-slim image from a RELOCATED path!
FROM debian:bookworm-slim AS smoke-test
ARG WITH_PGVECTOR=1
COPY --from=builder /opt/pgsql /tmp/relocated/pgsql

RUN set -eu; \
    useradd -m -s /bin/sh pgtest; \
    mkdir -p /tmp/pgtest/data /tmp/pgtest/run; \
    chown -R pgtest:pgtest /tmp/pgtest; \
    su -s /bin/sh pgtest -c ' \
        set -eu; \
        PG=/tmp/relocated/pgsql/bin; \
        umask 077; \
        PW=/tmp/pgtest/pw; \
        printf "SmokeTestPass123!\n" > "$PW"; \
        "$PG/initdb" -D /tmp/pgtest/data -U postgres --pwfile="$PW" \
            --encoding=UTF8 --locale-provider=builtin --builtin-locale=C.UTF-8 \
            --auth-local=scram-sha-256 --auth-host=scram-sha-256 >/dev/null; \
        rm -f "$PW"; \
        "$PG/pg_ctl" -D /tmp/pgtest/data -l /tmp/pgtest/pg.log \
            -o "-c listen_addresses='\'''\'' -c unix_socket_directories=/tmp/pgtest/run -c port=55432 -c shared_preload_libraries=pg_stat_statements" \
            -w start >/dev/null; \
        trap "$PG/pg_ctl -D /tmp/pgtest/data -m fast -w stop >/dev/null 2>&1 || true" EXIT; \
        "$PG/pg_isready" -q -h /tmp/pgtest/run -p 55432; \
        PGPASSWORD="SmokeTestPass123!" "$PG/psql" -h /tmp/pgtest/run -p 55432 -U postgres -d postgres -v ON_ERROR_STOP=1 \
            -c "SELECT version();" \
            -c "CREATE EXTENSION pg_stat_statements;" \
            -c "CREATE EXTENSION pg_trgm;" \
            -c "CREATE EXTENSION pgcrypto;" \
            -c "CREATE EXTENSION \"uuid-ossp\";"; \
        if [ "'"${WITH_PGVECTOR}"'" = "1" ]; then \
            PGPASSWORD="SmokeTestPass123!" "$PG/psql" -h /tmp/pgtest/run -p 55432 -U postgres -d postgres -v ON_ERROR_STOP=1 \
                -c "CREATE EXTENSION vector;" \
                -c "SELECT '\''[1,2,3]'\''::vector <-> '\''[1,2,4]'\''::vector;"; \
        fi; \
    '; \
    rm -rf /tmp/pgtest; \
    touch /tmp/relocated/pgsql/.smoke_ok

FROM scratch AS export
COPY --from=smoke-test /tmp/relocated/pgsql /pgsql
