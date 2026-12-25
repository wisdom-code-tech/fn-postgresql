#!/bin/sh
# Shared helpers for fn-postgresql lifecycle scripts (POSIX sh / dash compatible).

PG_MAJOR="19"
APP_NAME="${TRIM_APPNAME:-fn-postgresql}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

: "${TRIM_APPDEST:?TRIM_APPDEST is required}"
: "${TRIM_PKGETC:?TRIM_PKGETC is required}"
: "${TRIM_PKGVAR:?TRIM_PKGVAR is required}"
: "${TRIM_PKGTMP:?TRIM_PKGTMP is required}"

PG_HOME="${TRIM_APPDEST}/pgsql"
PG_BIN="${PG_HOME}/bin"
PG_CTL="${PG_BIN}/pg_ctl"
INITDB="${PG_BIN}/initdb"
PG_ISREADY="${PG_BIN}/pg_isready"
PSQL="${PG_BIN}/psql"

PGDATA_BASE="${TRIM_PKGVAR}/data"
PGDATA="${PGDATA_BASE}/pg${PG_MAJOR}"
RUN_DIR="${TRIM_PKGVAR}/run"
LOG_DIR="${TRIM_PKGVAR}/logs"
BACKUP_DIR="${TRIM_PKGVAR}/backups"
STARTUP_LOG="${LOG_DIR}/startup.log"

CONF_DIR="${TRIM_PKGETC}"
CONF_D_DIR="${CONF_DIR}/conf.d"
CONF_FILE="${CONF_DIR}/postgresql.conf"
FNOS_CONF_FILE="${CONF_D_DIR}/99-fnos.conf"
HBA_FILE="${CONF_DIR}/pg_hba.conf"
IDENT_FILE="${CONF_DIR}/pg_ident.conf"
TMPL_DIR="${TRIM_APPDEST}/templates"
# Versioned lock filename avoids deadlocking against older daemons that inherited v1 lock FD.
LOCK_FILE="${TRIM_PKGTMP}/fn-postgresql.v2.lock"
UPGRADE_BACKUP_POINTER="${TRIM_PKGTMP}/last-conf-backup"

log_msg() {
    printf '[%s] %s\n' "$APP_NAME" "$1" >&2
}

log_error() {
    msg="$1"
    printf '[%s] ERROR: %s\n' "$APP_NAME" "$msg" >&2
    if [ -n "${TRIM_TEMP_LOGFILE:-}" ]; then
        printf '%s\n' "$msg" >> "$TRIM_TEMP_LOGFILE" 2>/dev/null || true
    fi
}

die() {
    log_error "$1"
    exit "${2:-1}"
}

ensure_safe_dir_var() {
    _val="$1"
    _name="$2"
    case "$_val" in
        ""|"/"|"/vol"|"/vol"[0-9]|"/var"|"/var/apps"|"/etc"|"/tmp"|"/usr")
            die "Unsafe directory value for ${_name}."
            ;;
        /*)
            ;;
        *)
            die "${_name} must be an absolute path."
            ;;
    esac
    VAL="$_val" awk '
        BEGIN {
            v = ENVIRON["VAL"]
            if (index(v, "\n") > 0 || index(v, "\r") > 0 || index(v, "\047") > 0 || index(v, "\\") > 0) {
                exit 1
            }
        }
    ' || die "${_name} contains unsupported characters."
}

ensure_runtime_dirs() {
    ensure_safe_dir_var "$TRIM_PKGVAR" "TRIM_PKGVAR"
    ensure_safe_dir_var "$TRIM_PKGETC" "TRIM_PKGETC"
    ensure_safe_dir_var "$TRIM_PKGTMP" "TRIM_PKGTMP"

    mkdir -p "$PGDATA_BASE" "$RUN_DIR" "$LOG_DIR" "$CONF_D_DIR" "$TRIM_PKGTMP"
    chmod 700 "$PGDATA_BASE" "$RUN_DIR" "$LOG_DIR" "$CONF_D_DIR" "$TRIM_PKGTMP"
    if [ -d "$PGDATA" ]; then
        chmod 700 "$PGDATA"
    fi
}

is_truthy() {
    case "${1:-}" in
        true|TRUE|True|1|yes|YES|on|ON) return 0 ;;
        false|FALSE|False|0|no|NO|off|OFF|"") return 1 ;;
        *) return 2 ;;
    esac
}

validate_port() {
    VAL="$1" awk '
        BEGIN {
            p = ENVIRON["VAL"]
            if (p !~ /^[0-9]+$/) exit 1
            if (length(p) < 4 || length(p) > 5) exit 1
            if (substr(p, 1, 1) == "0") exit 1
            n = p + 0
            if (n < 1024 || n > 65535) exit 1
        }
    '
}

validate_host() {
    VAL="$1" awk '
        function valid_ipv4(s,    n, a, i) {
            n = split(s, a, ".")
            if (n != 4) return 0
            for (i = 1; i <= 4; i++) {
                if (a[i] !~ /^[0-9]+$/) return 0
                if (length(a[i]) > 1 && substr(a[i], 1, 1) == "0") return 0
                if ((a[i] + 0) > 255) return 0
            }
            return 1
        }
        function valid_ipv6(s) {
            if (index(s, ":") == 0) return 0
            if (s !~ /^[0-9A-Fa-f:.%]+$/) return 0
            if (index(s, ":::") > 0) return 0
            return 1
        }
        function valid_hostname(s) {
            if (length(s) < 1 || length(s) > 253) return 0
            if (s !~ /^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$/) return 0
            if (index(s, "..") > 0) return 0
            if (s ~ /^[0-9.]+$/) return 0
            return 1
        }
        BEGIN {
            h = ENVIRON["VAL"]
            if (length(h) < 1 || length(h) > 512) exit 1
            if (h !~ /^[A-Za-z0-9.:,*%-]+$/) exit 1
            if (substr(h, 1, 1) == "," || substr(h, length(h), 1) == ",") exit 1
            if (index(h, ",,") > 0) exit 1
            n = split(h, parts, ",")
            for (i = 1; i <= n; i++) {
                item = parts[i]
                if (item == "*" || item == "localhost") continue
                if (valid_ipv4(item)) continue
                if (valid_ipv6(item)) continue
                if (valid_hostname(item)) continue
                exit 1
            }
        }
    '
}

validate_identifier() {
    VAL="$1" awk '
        BEGIN {
            id = ENVIRON["VAL"]
            if (length(id) < 1 || length(id) > 63) exit 1
            if (id !~ /^[a-z_][a-z0-9_]*$/) exit 1
        }
    '
}

validate_password() {
    LC_ALL=C VAL="$1" awk '
        BEGIN {
            pw = ENVIRON["VAL"]
            len = length(pw)
            if (len < 8 || len > 256) exit 1
            if (index(pw, "\n") > 0 || index(pw, "\r") > 0) exit 1
            if (pw ~ /[[:cntrl:]]/) exit 1
        }
    '
}

resolve_timezone() {
    _tz="${TRIM_SYS_TIMEZONE:-}"
    if [ -n "$_tz" ]; then
        _ok="$(VAL="$_tz" awk '
            BEGIN {
                tz = ENVIRON["VAL"]
                if (tz ~ /^[A-Za-z0-9._+\/-]+$/ && index(tz, "..") == 0 && substr(tz, 1, 1) != "/") {
                    print "ok"
                }
            }
        ')"
        if [ "$_ok" = "ok" ] && { [ -f "${PG_HOME}/share/timezone/${_tz}" ] || [ -f "/usr/share/zoneinfo/${_tz}" ]; }; then
            printf '%s' "$_tz"
            return 0
        fi
    fi
    printf 'UTC'
}

escape_sql_literal() {
    VAL="$1" awk '
        BEGIN {
            s = ENVIRON["VAL"]
            out = ""
            for (i = 1; i <= length(s); i++) {
                ch = substr(s, i, 1)
                if (ch == "\047") out = out "\047\047"
                else out = out ch
            }
            printf "%s", out
        }
    '
}

escape_pgpass_field() {
    VAL="$1" awk '
        BEGIN {
            s = ENVIRON["VAL"]
            out = ""
            for (i = 1; i <= length(s); i++) {
                ch = substr(s, i, 1)
                if (ch == "\\") out = out "\\\\"
                else if (ch == ":") out = out "\\:"
                else out = out ch
            }
            printf "%s", out
        }
    '
}

render_template_atomic() {
    _tmpl="$1"
    _dest="$2"
    [ -f "$_tmpl" ] || die "Template not found: ${_tmpl}"
    _tmp="${_dest}.tmp.$$"
    (
        umask 077
        awk '
            function replace_all(str, pat, rep,    pos, plen, out) {
                plen = length(pat)
                out = ""
                while ((pos = index(str, pat)) > 0) {
                    out = out substr(str, 1, pos - 1) rep
                    str = substr(str, pos + plen)
                }
                return out str
            }
            {
                line = $0
                line = replace_all(line, "__DATA_DIR__", ENVIRON["R_DATA_DIR"])
                line = replace_all(line, "__HBA_FILE__", ENVIRON["R_HBA_FILE"])
                line = replace_all(line, "__IDENT_FILE__", ENVIRON["R_IDENT_FILE"])
                line = replace_all(line, "__LOG_DIR__", ENVIRON["R_LOG_DIR"])
                line = replace_all(line, "__RUN_DIR__", ENVIRON["R_RUN_DIR"])
                line = replace_all(line, "__TIMEZONE__", ENVIRON["R_TIMEZONE"])
                line = replace_all(line, "__HOST__", ENVIRON["R_HOST"])
                line = replace_all(line, "__PORT__", ENVIRON["R_PORT"])
                print line
            }
        ' "$_tmpl" > "$_tmp"
    ) || {
        rm -f "$_tmp"
        die "Failed to render configuration template: ${_dest}"
    }
    chmod 600 "$_tmp"
    mv -f "$_tmp" "$_dest"
    unset R_DATA_DIR R_HBA_FILE R_IDENT_FILE R_LOG_DIR R_RUN_DIR R_TIMEZONE R_HOST R_PORT
}

write_fnos_conf_atomic() {
    _host="$1"
    _port="$2"
    R_DATA_DIR="" \
    R_HBA_FILE="" \
    R_IDENT_FILE="" \
    R_LOG_DIR="" \
    R_RUN_DIR="$RUN_DIR" \
    R_TIMEZONE="" \
    R_HOST="$_host" \
    R_PORT="$_port" \
    render_template_atomic "${TMPL_DIR}/99-fnos.conf.tmpl" "$FNOS_CONF_FILE"
}

read_fnos_conf_value() {
    _key="$1"
    _default="$2"
    if [ ! -f "$FNOS_CONF_FILE" ]; then
        printf '%s' "$_default"
        return 0
    fi
    _val="$(KEY="$_key" awk '
        BEGIN { k = ENVIRON["KEY"] }
        /^[[:space:]]*#/ { next }
        {
            if (match($0, "^[[:space:]]*" k "[[:space:]]*=")) {
                v = substr($0, RLENGTH + 1)
                sub(/[[:space:]]*#.*$/, "", v)
                sub(/^[[:space:]]+/, "", v)
                sub(/[[:space:]]+$/, "", v)
                if (length(v) >= 2 && substr(v, 1, 1) == "\047" && substr(v, length(v), 1) == "\047") {
                    v = substr(v, 2, length(v) - 2)
                }
                val = v
            }
        }
        END { if (val != "") print val }
    ' "$FNOS_CONF_FILE")"
    if [ -n "$_val" ]; then
        printf '%s' "$_val"
    else
        printf '%s' "$_default"
    fi
}

check_pg_major_compat() {
    if [ -f "${PGDATA}/PG_VERSION" ]; then
        _ver="$(tr -d '[:space:]' < "${PGDATA}/PG_VERSION")"
        if [ "$_ver" != "$PG_MAJOR" ]; then
            die "Data directory ${PGDATA} is PostgreSQL ${_ver}, expected ${PG_MAJOR}. Back up and migrate before starting."
        fi
        return 0
    fi

    for _d in "${PGDATA_BASE}"/pg*; do
        [ -d "$_d" ] || continue
        [ "$_d" = "$PGDATA" ] && continue
        if [ -f "${_d}/PG_VERSION" ]; then
            _other="$(tr -d '[:space:]' < "${_d}/PG_VERSION")"
            if [ "$_other" != "$PG_MAJOR" ]; then
                die "Detected existing PostgreSQL ${_other} cluster at ${_d}. Cross-major upgrade to ${PG_MAJOR} requires manual pg_dumpall/pg_upgrade migration."
            fi
        fi
    done
}

is_pid_postgres() {
    _pid="$1"
    case "$_pid" in
        ""|*[!0-9]*) return 1 ;;
    esac
    kill -0 "$_pid" 2>/dev/null || return 1
    if [ -r "/proc/${_pid}/cmdline" ]; then
        if tr '\0' ' ' < "/proc/${_pid}/cmdline" 2>/dev/null | grep -q 'postgres'; then
            return 0
        fi
        return 1
    fi
    return 0
}

clean_stale_pid() {
    _pidfile="${PGDATA}/postmaster.pid"
    if [ -f "$_pidfile" ]; then
        _pid="$(head -n 1 "$_pidfile" 2>/dev/null | tr -d '[:space:]')"
        if ! is_pid_postgres "$_pid"; then
            log_msg "Removing stale postmaster.pid (pid=${_pid:-unknown})"
            rm -f "$_pidfile"
        fi
    fi

    # Clean stale Unix socket lock files only when their recorded PID is no longer a postgres process.
    for _slock in "${RUN_DIR}"/.s.PGSQL.*.lock; do
        [ -f "$_slock" ] || continue
        _spid="$(head -n 1 "$_slock" 2>/dev/null | tr -d '[:space:]')"
        if ! is_pid_postgres "$_spid"; then
            _sock="${_slock%.lock}"
            log_msg "Removing stale socket lock ${_slock} (pid=${_spid:-unknown})"
            rm -f "$_slock" "$_sock"
        fi
    done
}

is_pg_process_running() {
    [ -x "$PG_CTL" ] || return 1
    [ -f "${PGDATA}/postmaster.pid" ] || return 1
    _pid="$(head -n 1 "${PGDATA}/postmaster.pid" 2>/dev/null | tr -d '[:space:]')"
    is_pid_postgres "$_pid" || return 1
    "$PG_CTL" -D "$PGDATA" status >/dev/null 2>&1 9>&-
}

is_pg_ready() {
    _port="$1"
    [ -x "$PG_ISREADY" ] || return 1
    is_pg_process_running || return 1
    "$PG_ISREADY" -q -h "$RUN_DIR" -p "$_port" 9>&-
}

backup_configs() {
    ensure_safe_dir_var "$TRIM_PKGVAR" "TRIM_PKGVAR"
    ensure_safe_dir_var "$TRIM_PKGETC" "TRIM_PKGETC"
    ensure_safe_dir_var "$TRIM_PKGTMP" "TRIM_PKGTMP"

    if [ ! -f "$CONF_FILE" ] && [ ! -f "$HBA_FILE" ] && [ ! -f "$FNOS_CONF_FILE" ]; then
        return 0
    fi

    _old_ver="${TRIM_OLD_APPVER:-unknown}"
    _safe_ver="$(VAL="$_old_ver" awk '
        BEGIN {
            v = ENVIRON["VAL"]
            gsub(/[^A-Za-z0-9._-]/, "_", v)
            if (v == "") v = "unknown"
            print v
        }
    ')"
    _stamp="$(date +%Y%m%d%H%M%S)"
    _dest="${BACKUP_DIR}/conf-${_stamp}-${_safe_ver}"
    (
        umask 077
        mkdir -p "$_dest"
        [ -f "$CONF_FILE" ] && cp -p "$CONF_FILE" "${_dest}/postgresql.conf"
        [ -f "$HBA_FILE" ] && cp -p "$HBA_FILE" "${_dest}/pg_hba.conf"
        [ -f "$IDENT_FILE" ] && cp -p "$IDENT_FILE" "${_dest}/pg_ident.conf"
        if [ -d "$CONF_D_DIR" ]; then
            cp -Rp "$CONF_D_DIR" "${_dest}/conf.d"
        fi
        printf '%s\n' "$_dest" > "$UPGRADE_BACKUP_POINTER"
    )
    chmod 700 "$BACKUP_DIR" "$_dest" 2>/dev/null || true

    # Retain only the 5 most recent configuration snapshots (names sort chronologically).
    set -- "${BACKUP_DIR}"/conf-*
    if [ -d "$1" ]; then
        _remove_count=$(($# - 5))
        while [ "$_remove_count" -gt 0 ]; do
            rm -rf "$1"
            shift
            _remove_count=$((_remove_count - 1))
        done
    fi
    log_msg "Backed up existing PostgreSQL configuration to ${_dest}."
}

check_port_available() {
    _port="$1"
    if command -v ss >/dev/null 2>&1; then
        if ss -ltnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${_port}$"; then
            return 1
        fi
        return 0
    fi
    if command -v netstat >/dev/null 2>&1; then
        if netstat -ltn 2>/dev/null | awk 'NR>2 {print $4}' | grep -Eq "[:.]${_port}$"; then
            return 1
        fi
        return 0
    fi
    return 0
}

rotate_startup_log() {
    if [ -f "$STARTUP_LOG" ]; then
        _size="$(wc -c < "$STARTUP_LOG" 2>/dev/null | tr -d '[:space:]')"
        case "$_size" in
            ""|*[!0-9]*) _size=0 ;;
        esac
        if [ "$_size" -gt 5242880 ]; then
            mv -f "$STARTUP_LOG" "${STARTUP_LOG}.1" 2>/dev/null || : > "$STARTUP_LOG"
        fi
    fi
}
