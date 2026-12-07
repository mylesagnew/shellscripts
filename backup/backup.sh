#!/usr/bin/env bash
#
# backup.sh: encrypted file and MySQL backup with local retention and optional
# upload to an rclone remote or an FTP(S) server.
#
# https://github.com/mylesagnew/shellscripts
#
# Run as root (it reads whatever BACKUP_ITEMS names). Settings come from .env
# next to this script, or the file given with --config. Start with --check.
#
# Security notes for reviewers:
#   * The config file is parsed for known keys only and never sourced.
#   * No password goes on a command line: MySQL reads an owner-only option file,
#     openssl reads the passphrase from a file descriptor, and curl reads the FTP
#     login from stdin. `ps` shows none of them.
#   * With encryption on, the archive streams from tar straight into openssl, so
#     an unencrypted copy is never written to LOCALDIR.
#   * Temporary files live in a private mktemp folder inside TEMPDIR, and only
#     that folder is deleted. A TEMPDIR of "/" cannot wipe the disk.
#   * Retention deletes only this host's archives, and never after a failed run.

SCRIPT_VERSION="1.0.0"

# Keys the config file may set. Anything else in it is ignored with a warning.
CONFIG_KEYS="ENCRYPTFLG BACKUPPASS LOCALDIR TEMPDIR LOGFILE BACKUP_ITEMS LOCALAGEDAILIES
MYSQL_BACKUP_FLG MYSQL_USER MYSQL_ROOT_PASSWORD MYSQL_BACKUP_ALL MYSQL_DATABASE_NAME
RCLONE_FLG RCLONE_NAME RCLONE_FOLDER FTP_FLG FTP_HOST FTP_USER FTP_PASS FTP_DIR FTP_TLS"

# OpenSSL settings. Changing them breaks the documented decrypt command for
# existing backups, so they stay as they were in earlier versions.
OPENSSL_ARGS=(enc -aes256 -pbkdf2 -iter 100000 -md sha256)

EXIT_OK=0
EXIT_ERROR=1
EXIT_USAGE=2
EXIT_PARTIAL=3

CONFIG_FILE=".env"
CHECK_ONLY=0

# Run state.
FAILED=0
LOG_READY=0
WORK_DIR=""
PARTIAL_FILE=""
OUT_FILE=""
ITEMS=()
DATABASES=()

###############################################################################
# Output
###############################################################################

log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') - $*"
    if ((LOG_READY)); then
        printf '%s\n' "$line" | tee -a "$LOGFILE"
    else
        printf '%s\n' "$line"
    fi
}
warn() { log "WARNING: $*" >&2; }
err() { log "ERROR: $*" >&2; }
die() {
    local code="$1"
    shift
    err "$*"
    exit "$code"
}

usage() {
    cat <<EOF
Usage: sudo $(basename "$0") [options]

Archive BACKUP_ITEMS (and optional MySQL dumps), encrypt the archive, keep
LOCALAGEDAILIES days of local copies, and optionally upload with rclone or FTP(S).

Options:
  -c, --config FILE  Read settings from FILE (default: .env next to this script)
      --check        Validate the settings and tools, show the plan, back up nothing
  -h, --help         Show this help
  -V, --version      Show the version

Exit codes: 0 success, 1 error (nothing was backed up), 2 bad usage,
3 partial (an archive was made, but a dump or upload failed).
EOF
}

parse_args() {
    while (($#)); do
        case "$1" in
        -c | --config)
            [[ $# -ge 2 && -n "$2" ]] || die "$EXIT_USAGE" "$1 needs a file"
            # A path given on the command line is relative to where you ran it.
            CONFIG_FILE="$2"
            [[ "$CONFIG_FILE" == /* ]] || CONFIG_FILE="$PWD/$CONFIG_FILE"
            shift
            ;;
        --check) CHECK_ONLY=1 ;;
        -h | --help)
            usage
            exit "$EXIT_OK"
            ;;
        -V | --version)
            printf '%s\n' "$SCRIPT_VERSION"
            exit "$EXIT_OK"
            ;;
        *) die "$EXIT_USAGE" "Unknown option: $1 (see --help)" ;;
        esac
        shift
    done
}

###############################################################################
# Configuration
###############################################################################

is_config_key() {
    case " $(printf '%s' "$CONFIG_KEYS" | tr '\n' ' ') " in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
    esac
}

# Read KEY=value lines (with optional "export " and quotes) for known keys.
# The file is never executed.
load_config() {
    local file="$1" line key value re='^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$'
    [[ -f "$file" && -r "$file" ]] || die "$EXIT_ERROR" "Config file not found: $file (copy .env.example to .env)"
    if [[ -n "$(find "$file" -maxdepth 0 \( -perm -g+r -o -perm -o+r \) 2>/dev/null)" ]]; then
        warn "$file can be read by other users and may hold passwords. Fix it with: chmod 600 $file"
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ $re ]] || continue
        key="${BASH_REMATCH[2]}"
        value="${BASH_REMATCH[3]}"
        value="${value%"${value##*[![:space:]]}"}"
        if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
            value="${value:1:${#value}-2}"
        fi
        if is_config_key "$key"; then
            printf -v "$key" '%s' "$value"
        else
            warn "Ignoring unknown setting $key in $file"
        fi
    done <"$file"
}

apply_defaults() {
    ENCRYPTFLG="${ENCRYPTFLG:-true}"
    BACKUPPASS="${BACKUPPASS:-}"
    LOCALDIR="${LOCALDIR:-/opt/backups}"
    TEMPDIR="${TEMPDIR:-/opt/backups/temp}"
    LOGFILE="${LOGFILE:-/opt/backups/backup.log}"
    BACKUP_ITEMS="${BACKUP_ITEMS:-}"
    LOCALAGEDAILIES="${LOCALAGEDAILIES:-7}"
    MYSQL_BACKUP_FLG="${MYSQL_BACKUP_FLG:-false}"
    MYSQL_USER="${MYSQL_USER:-root}"
    MYSQL_ROOT_PASSWORD="${MYSQL_ROOT_PASSWORD:-}"
    MYSQL_BACKUP_ALL="${MYSQL_BACKUP_ALL:-false}"
    MYSQL_DATABASE_NAME="${MYSQL_DATABASE_NAME:-}"
    RCLONE_FLG="${RCLONE_FLG:-false}"
    RCLONE_NAME="${RCLONE_NAME:-}"
    RCLONE_FOLDER="${RCLONE_FOLDER:-}"
    FTP_FLG="${FTP_FLG:-false}"
    FTP_HOST="${FTP_HOST:-}"
    FTP_USER="${FTP_USER:-}"
    FTP_PASS="${FTP_PASS:-}"
    FTP_DIR="${FTP_DIR:-}"
    FTP_TLS="${FTP_TLS:-true}"
}

# Split a comma- or space-separated list into the named array, with globbing
# off so "/home/*" stays literal.
split_list() {
    local name="$1" value="$2" item out=()
    local IFS=$', \t'
    set -f
    for item in $value; do out+=("$item"); done
    set +f
    if ((${#out[@]})); then
        eval "$name=(\"\${out[@]}\")"
    else
        eval "$name=()"
    fi
}

require_bool() {
    case "${!1}" in
    true | false) ;;
    *) die "$EXIT_ERROR" "$1 must be true or false (got '${!1}')." ;;
    esac
}

require_abs_path() {
    [[ "${!1}" == /* && "${!1}" != *change_me* ]] || die "$EXIT_ERROR" "$1 must be an absolute path (got '${!1}')."
}

validate_config() {
    local v item
    for v in ENCRYPTFLG MYSQL_BACKUP_FLG MYSQL_BACKUP_ALL RCLONE_FLG FTP_FLG FTP_TLS; do require_bool "$v"; done
    for v in LOCALDIR TEMPDIR LOGFILE; do require_abs_path "$v"; done
    LOCALDIR="${LOCALDIR%/}"
    TEMPDIR="${TEMPDIR%/}"
    [[ -n "$LOCALDIR" ]] || die "$EXIT_ERROR" "LOCALDIR cannot be /."
    [[ "$LOCALAGEDAILIES" =~ ^[1-9][0-9]*$ ]] || die "$EXIT_ERROR" "LOCALAGEDAILIES must be a whole number of days (1 or more)."

    if [[ "$ENCRYPTFLG" == true ]]; then
        [[ -n "$BACKUPPASS" && "$BACKUPPASS" != "change_me" ]] ||
            die "$EXIT_ERROR" "ENCRYPTFLG is true but BACKUPPASS is empty or still the placeholder."
        ((${#BACKUPPASS} >= 12)) || warn "BACKUPPASS is shorter than 12 characters. Use a long random passphrase."
    else
        warn "Encryption is off. The archive will hold your data in the clear."
    fi

    split_list ITEMS "$BACKUP_ITEMS"
    if ! ((${#ITEMS[@]})) && [[ "$MYSQL_BACKUP_FLG" != true ]]; then
        die "$EXIT_ERROR" "Nothing to back up: set BACKUP_ITEMS or enable MYSQL_BACKUP_FLG."
    fi
    if ((${#ITEMS[@]})); then
        for item in "${ITEMS[@]}"; do
            [[ "$item" == /* ]] || die "$EXIT_ERROR" "BACKUP_ITEMS entries must be absolute paths: $item"
            [[ -e "$item" ]] || die "$EXIT_ERROR" "BACKUP_ITEMS entry does not exist: $item"
        done
    fi

    if [[ "$MYSQL_BACKUP_FLG" == true ]]; then
        [[ "$MYSQL_ROOT_PASSWORD" != "change_me" ]] || die "$EXIT_ERROR" "MYSQL_ROOT_PASSWORD is still the placeholder."
        [[ "$MYSQL_USER" =~ ^[A-Za-z0-9_.@-]+$ ]] || die "$EXIT_ERROR" "MYSQL_USER has unexpected characters."
        DATABASES=()
        if [[ "$MYSQL_BACKUP_ALL" != true ]]; then
            split_list DATABASES "$MYSQL_DATABASE_NAME"
        fi
        if ((${#DATABASES[@]})); then
            for item in "${DATABASES[@]}"; do
                # A name starting with "-" would be read as a mysqldump option.
                [[ "$item" =~ ^[A-Za-z0-9_\$][A-Za-z0-9_\$-]*$ ]] ||
                    die "$EXIT_ERROR" "Unsupported database name in MYSQL_DATABASE_NAME: $item"
            done
        fi
    fi

    if [[ "$RCLONE_FLG" == true ]]; then
        [[ -n "$RCLONE_NAME" && "$RCLONE_NAME" != your_rclone_name ]] ||
            die "$EXIT_ERROR" "RCLONE_FLG is true but RCLONE_NAME is not set."
    fi
    if [[ "$FTP_FLG" == true ]]; then
        [[ "$FTP_HOST" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ && "$FTP_HOST" != your_ftp_host ]] ||
            die "$EXIT_ERROR" "FTP_HOST must be a host name (optionally host:port)."
        [[ -n "$FTP_USER" && -n "$FTP_PASS" && "$FTP_PASS" != your_ftp_pass ]] ||
            die "$EXIT_ERROR" "FTP_FLG is true but FTP_USER or FTP_PASS is not set."
        [[ "$FTP_DIR" =~ ^[A-Za-z0-9._/-]*$ && "$FTP_DIR" != *..* ]] ||
            die "$EXIT_ERROR" "FTP_DIR may only use letters, digits, . _ - and /."
        if [[ "$FTP_TLS" != true ]]; then
            warn "FTP_TLS is false: the FTP login and the archive cross the network unencrypted."
        fi
    fi
}

check_commands() {
    local cmd cmds=(tar gzip find date hostname)
    [[ "$ENCRYPTFLG" == true ]] && cmds+=(openssl)
    [[ "$MYSQL_BACKUP_FLG" == true ]] && cmds+=(mysqldump)
    [[ "$RCLONE_FLG" == true ]] && cmds+=(rclone)
    [[ "$FTP_FLG" == true ]] && cmds+=(curl)
    for cmd in "${cmds[@]}"; do
        command -v "$cmd" >/dev/null 2>&1 || die "$EXIT_ERROR" "$cmd is required but not installed."
    done
    if command -v sha256sum >/dev/null 2>&1; then
        SHA_CMD=(sha256sum)
    elif command -v shasum >/dev/null 2>&1; then
        SHA_CMD=(shasum -a 256)
    else
        die "$EXIT_ERROR" "sha256sum (or shasum) is required but not installed."
    fi
}

require_root() {
    [[ "$(id -u)" -eq 0 ]] || die "$EXIT_ERROR" "This script must be run as root (try: sudo $0)."
}

print_plan() {
    log "Plan:"
    log "  Archive: ${ITEMS[*]:-(no files)} -> $LOCALDIR/${HOST}_<timestamp>.tgz$([[ "$ENCRYPTFLG" == true ]] && printf '.enc')"
    if [[ "$MYSQL_BACKUP_FLG" == true ]]; then
        log "  MySQL: ${DATABASES[*]:-all databases} (user $MYSQL_USER)"
    fi
    log "  Keep: $LOCALAGEDAILIES days of ${HOST}_* archives in $LOCALDIR"
    [[ "$RCLONE_FLG" == true ]] && log "  Upload: rclone ${RCLONE_NAME}:${RCLONE_FOLDER}"
    [[ "$FTP_FLG" == true ]] && log "  Upload: $([[ "$FTP_TLS" == true ]] && printf 'FTPS' || printf 'FTP (plaintext)') ${FTP_HOST}/${FTP_DIR}"
    return 0
}

###############################################################################
# Backup steps
###############################################################################

# Escape a value for a double-quoted string in a MySQL option file or a curl
# config file: both treat backslash and double quote as escapes.
quote_conf() {
    local v="$1"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    printf '"%s"' "$v"
}

mysql_backup() {
    [[ "$MYSQL_BACKUP_FLG" == true ]] || return 0
    local opts=() dumps=() db file

    # The password goes in an owner-only option file, not on the command line.
    # With no password set, mysqldump uses socket authentication.
    if [[ -n "$MYSQL_ROOT_PASSWORD" ]]; then
        printf '[client]\nuser=%s\npassword=%s\n' "$(quote_conf "$MYSQL_USER")" "$(quote_conf "$MYSQL_ROOT_PASSWORD")" >"$WORK_DIR/my.cnf"
        opts=("--defaults-extra-file=$WORK_DIR/my.cnf")
    else
        opts=("--user=$MYSQL_USER")
    fi
    # Consistent InnoDB snapshot without locking tables; include routines and events.
    opts+=(--single-transaction --routines --events)

    if ((${#DATABASES[@]})); then
        for db in "${DATABASES[@]}"; do dumps+=("$db"); done
    else
        dumps=(ALL)
    fi

    for db in "${dumps[@]}"; do
        if [[ "$db" == ALL ]]; then
            file="$WORK_DIR/mysql_${BACKUPDATE}.sql"
            log "Dumping all MySQL databases"
            set -- --all-databases
        else
            file="$WORK_DIR/${db}_${BACKUPDATE}.sql"
            log "Dumping MySQL database: $db"
            set -- --databases "$db"
        fi
        if mysqldump "${opts[@]}" "$@" >"$file" 2>>"$LOGFILE"; then
            ITEMS+=("$file")
        else
            err "MySQL dump failed for $db (see $LOGFILE)."
            rm -f "$file"
            FAILED=$((FAILED + 1))
        fi
    done
    rm -f "$WORK_DIR/my.cnf"
}

create_archive() {
    ((${#ITEMS[@]})) || die "$EXIT_ERROR" "Nothing to archive (every MySQL dump failed and BACKUP_ITEMS is empty)."
    local final tar_rc enc_rc
    final="$LOCALDIR/${HOST}_${BACKUPDATE}.tgz"
    [[ "$ENCRYPTFLG" == true ]] && final="${final}.enc"
    PARTIAL_FILE="${final}.partial"

    log "Creating archive $final"
    if [[ "$ENCRYPTFLG" == true ]]; then
        # tar streams straight into openssl: no unencrypted copy hits the disk.
        # The passphrase arrives on file descriptor 3, not in argv.
        set +e
        tar -czf - "${ITEMS[@]}" 2>>"$LOGFILE" |
            openssl "${OPENSSL_ARGS[@]}" -pass fd:3 -out "$PARTIAL_FILE" 2>>"$LOGFILE" 3< <(printf '%s' "$BACKUPPASS")
        tar_rc="${PIPESTATUS[0]}" enc_rc="${PIPESTATUS[1]}"
        set -e
    else
        set +e
        tar -czf "$PARTIAL_FILE" "${ITEMS[@]}" 2>>"$LOGFILE"
        tar_rc=$? enc_rc=0
        set -e
    fi

    # GNU tar exits 1 when a file changed while it was read: the archive is
    # still usable, so warn rather than fail. Anything else is fatal.
    if ((tar_rc == 1)); then
        warn "tar reported files that changed during the backup (see $LOGFILE)."
    elif ((tar_rc != 0)); then
        die "$EXIT_ERROR" "tar failed with exit code $tar_rc (see $LOGFILE)."
    fi
    ((enc_rc == 0)) || die "$EXIT_ERROR" "openssl failed to encrypt the archive (see $LOGFILE)."
    [[ -s "$PARTIAL_FILE" ]] || die "$EXIT_ERROR" "The archive is empty."

    mv -f "$PARTIAL_FILE" "$final"
    PARTIAL_FILE=""
    OUT_FILE="$final"
    (cd "$LOCALDIR" && "${SHA_CMD[@]}" "$(basename "$final")" >"$(basename "$final").sha256")
    log "Archive ready: $final ($(du -h "$final" | awk '{print $1}')), checksum in $(basename "$final").sha256"
}

rclone_upload() {
    [[ "$RCLONE_FLG" == true ]] || return 0
    log "Uploading to rclone remote ${RCLONE_NAME}:${RCLONE_FOLDER}"
    if rclone copy "$OUT_FILE" "${RCLONE_NAME}:${RCLONE_FOLDER}" 2>>"$LOGFILE" &&
        rclone copy "${OUT_FILE}.sha256" "${RCLONE_NAME}:${RCLONE_FOLDER}" 2>>"$LOGFILE"; then
        log "rclone upload complete."
    else
        err "rclone upload failed (see $LOGFILE)."
        FAILED=$((FAILED + 1))
    fi
}

ftp_upload() {
    [[ "$FTP_FLG" == true ]] || return 0
    local dir="${FTP_DIR#/}" tls=() file
    dir="${dir%/}"
    [[ "$FTP_TLS" == true ]] && tls=(--ssl-reqd)
    log "Uploading to ${FTP_HOST}/${dir}"
    for file in "$OUT_FILE" "${OUT_FILE}.sha256"; do
        # The login goes to curl on stdin, so it never shows in `ps`.
        if ! printf 'user = %s\n' "$(quote_conf "${FTP_USER}:${FTP_PASS}")" |
            curl --config - --silent --show-error --fail \
                --connect-timeout 30 --retry 3 --ftp-create-dirs ${tls[@]+"${tls[@]}"} \
                -T "$file" "ftp://${FTP_HOST}/${dir:+$dir/}" 2>>"$LOGFILE"; then
            err "FTP upload of $(basename "$file") failed (see $LOGFILE)."
            FAILED=$((FAILED + 1))
            return 0
        fi
    done
    log "FTP upload complete."
}

prune_old() {
    local f count=0
    while IFS= read -r f; do
        rm -f "$f"
        log "Deleted old backup: $f"
        count=$((count + 1))
    done < <(find "$LOCALDIR" -maxdepth 1 -type f \
        \( -name "${HOST}_[0-9]*.tgz" -o -name "${HOST}_[0-9]*.tgz.enc" -o -name "${HOST}_[0-9]*.tgz*.sha256" \) \
        -mtime +"$LOCALAGEDAILIES")
    log "Retention: deleted $count file(s) older than $LOCALAGEDAILIES days."
}

###############################################################################
# Main
###############################################################################

cleanup() {
    if [[ -n "$PARTIAL_FILE" ]]; then rm -f "$PARTIAL_FILE"; fi
    # Only the private folder this run created, never TEMPDIR itself.
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then rm -rf "$WORK_DIR"; fi
}

main() {
    set -Eeuo pipefail
    # Archives, dumps, option files and the log are owner-only.
    umask 077
    local start
    start="$(date +%s)"
    parse_args "$@"
    # The default .env lives next to the script, so cron works from any folder.
    cd "$(dirname "$0")" || die "$EXIT_ERROR" "Cannot change to the script's folder."
    load_config "$CONFIG_FILE"
    apply_defaults
    validate_config
    check_commands
    HOST="$(hostname | tr -cd 'A-Za-z0-9.-')"
    HOST="${HOST:-host}"
    BACKUPDATE="$(date +%Y%m%d%H%M%S)"

    if ((CHECK_ONLY)); then
        print_plan
        log "Check passed. Nothing was backed up."
        exit "$EXIT_OK"
    fi

    require_root
    trap cleanup EXIT
    mkdir -p "$LOCALDIR" "$TEMPDIR" "$(dirname "$LOGFILE")"
    touch "$LOGFILE"
    LOG_READY=1
    WORK_DIR="$(mktemp -d "$TEMPDIR/backup.XXXXXX")"

    log "Starting backup ($SCRIPT_VERSION)"
    print_plan
    mysql_backup
    create_archive
    rclone_upload
    ftp_upload

    if ((FAILED)); then
        err "Finished with $FAILED failure(s) in $(($(date +%s) - start))s. Old backups were kept."
        exit "$EXIT_PARTIAL"
    fi
    prune_old
    log "Backup complete in $(($(date +%s) - start))s: $OUT_FILE"
}

# Run main only when executed, so the tests can source this file.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
