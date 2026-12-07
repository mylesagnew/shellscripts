#!/usr/bin/env bats
#
# Tests for backup/backup.sh. Real tar, gzip and openssl do the work, so the
# encrypted archive is decrypted and checked with the README's own command.
# mysqldump, rclone and curl are stubs (tests/stubs) that record what they got.
# `id` is stubbed to report root; nothing outside $BATS_TEST_TMPDIR is touched.
#
# SC2016: some config lines are single-quoted so the script, not the test, sees them.
# SC2030/SC2031: each test sets stub switches for itself; that is the intent.
# shellcheck disable=SC2016,SC2030,SC2031

REPO="${BATS_TEST_DIRNAME}/.."
PASS="correct horse battery staple"

setup() {
    REAL_OPENSSL="$(command -v openssl)"
    export REAL_OPENSSL
    T="$BATS_TEST_TMPDIR"
    STATE="$T/state"
    CALLS="$T/calls"
    export STATE CALLS
    mkdir -p "$STATE" "$T/bin" "$T/data/docs"
    : >"$CALLS"
    cp "$REPO/backup/backup.sh" "$T/bin/"
    SCRIPT="$T/bin/backup.sh"
    export PATH="$REPO/tests/stubs:$PATH"
    unset STUB_UID MYSQLDUMP_FAIL RCLONE_FAIL CURL_FAIL

    echo "quarterly figures" >"$T/data/docs/report.txt"
    LOCAL="$T/backups"
    write_config
}

# write_config [extra KEY=value lines...]
write_config() {
    {
        echo "ENCRYPTFLG=true"
        echo "BACKUPPASS=\"$PASS\""
        echo "LOCALDIR=$LOCAL"
        echo "TEMPDIR=$T/tmp"
        echo "LOGFILE=$T/log/backup.log"
        echo "BACKUP_ITEMS=$T/data"
        echo "MYSQL_BACKUP_FLG=false"
        echo "LOCALAGEDAILIES=7"
        printf '%s\n' "$@"
    } >"$T/bin/.env"
    chmod 600 "$T/bin/.env"
}

archives() { find "$LOCAL" -maxdepth 1 -type f -name '*.tgz*' ! -name '*.sha256' 2>/dev/null | sort; }

# --- Command line and config ------------------------------------------------

@test "--help, --version and bad options" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--check"* ]]
    run bash "$SCRIPT" --version
    [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    run bash "$SCRIPT" --bogus
    [ "$status" -eq 2 ]
}

@test "--check validates and backs up nothing" {
    run bash "$SCRIPT" --check
    [ "$status" -eq 0 ]
    [[ "$output" == *"Check passed"* ]]
    [ ! -d "$LOCAL" ]
}

@test "--config resolves relative to the caller's folder" {
    cp "$T/bin/.env" "$T/other.env"
    rm "$T/bin/.env"
    cd "$T"
    run bash "$SCRIPT" --check --config other.env
    [ "$status" -eq 0 ]
}

@test "the config file is parsed, never executed" {
    write_config 'touch "$STATE/pwned"' "LOGFILE=\$(touch $STATE/pwned2)/x"
    run bash "$SCRIPT" --check
    [ ! -e "$STATE/pwned" ]
    [ ! -e "$STATE/pwned2" ]
    # The command substitution stays a literal, relative path and is refused.
    [ "$status" -eq 1 ]
}

@test "unknown settings get a warning" {
    write_config "PATH=/tmp/evil"
    run bash "$SCRIPT" --check
    [ "$status" -eq 0 ]
    [[ "$output" == *"Ignoring unknown setting PATH"* ]]
}

@test "a config readable by others gets a warning" {
    chmod 644 "$T/bin/.env"
    run bash "$SCRIPT" --check
    [[ "$output" == *"chmod 600"* ]]
}

@test "bad settings are refused before anything runs" {
    write_config "BACKUPPASS=change_me"
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    write_config "BACKUP_ITEMS=$T/missing"
    run bash "$SCRIPT" --check
    [[ "$output" == *"does not exist"* ]]
    write_config "BACKUP_ITEMS=relative/path"
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    write_config "ENCRYPTFLG=yes"
    run bash "$SCRIPT" --check
    [[ "$output" == *"must be true or false"* ]]
    write_config "LOCALAGEDAILIES=0"
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    write_config "LOCALDIR=change_me"
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
}

@test "a non-root user is refused" {
    export STUB_UID=1000
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"must be run as root"* ]]
}

# --- Encrypted archive ------------------------------------------------------

@test "makes an encrypted archive that the README command decrypts" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    enc="$(archives)"
    [[ "$enc" == *.tgz.enc ]]
    printf '%s' "$PASS" >"$T/pass"
    "$REAL_OPENSSL" enc -d -aes256 -pbkdf2 -iter 100000 -md sha256 -pass file:"$T/pass" -in "$enc" -out "$T/restore.tgz"
    tar -tzf "$T/restore.tgz" | grep -q 'docs/report.txt'
}

@test "no unencrypted archive is ever left in LOCALDIR" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -z "$(find "$LOCAL" -name '*.tgz')" ]
    [ -z "$(find "$LOCAL" -name '*.partial')" ]
}

@test "the passphrase is never on openssl's command line" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^openssl .*-pass fd:3' "$CALLS"
    run grep -c "$PASS" "$CALLS"
    [ "$output" = "0" ]
}

@test "the archive has a checksum that verifies" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cd "$LOCAL"
    sum="$(ls ./*.sha256)"
    if command -v sha256sum >/dev/null; then sha256sum -c "$sum"; else shasum -a 256 -c "$sum"; fi
}

@test "archives, checksum and log are owner-only" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -z "$(find "$LOCAL" "$T/log" -type f \( -perm -g+r -o -perm -o+r \))" ]
}

@test "encryption off makes a plain .tgz and warns" {
    write_config "ENCRYPTFLG=false"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Encryption is off"* ]]
    [[ "$(archives)" == *.tgz ]]
}

@test "the temp folder is private and only it is removed" {
    mkdir -p "$T/tmp"
    echo keep >"$T/tmp/canary"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    # The old script ran rm -rf "$TEMPDIR"/*; this one never touches neighbours.
    [ -f "$T/tmp/canary" ]
    [ -z "$(find "$T/tmp" -name 'backup.*')" ]
}

# --- MySQL ------------------------------------------------------------------

@test "MySQL password goes in an owner-only option file, never argv" {
    write_config "MYSQL_BACKUP_FLG=true" "MYSQL_ROOT_PASSWORD=s3cr3t-db-pass" "MYSQL_DATABASE_NAME=shop, blog"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    run grep -c 's3cr3t-db-pass' "$CALLS"
    [ "$output" = "0" ]
    grep -q 'password="s3cr3t-db-pass"' "$STATE/mycnf"
    [ "$(sort -u "$STATE/mycnf-mode")" = "-rw-------" ]
    # Comma-and-space list splits into two dumps.
    [ "$(grep -c '^mysqldump ' "$CALLS")" -eq 2 ]
    grep -q -- '--single-transaction' "$CALLS"
}

@test "no MySQL password means socket authentication" {
    write_config "MYSQL_BACKUP_FLG=true" "MYSQL_BACKUP_ALL=true"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^mysqldump --user=root .*--all-databases' "$CALLS"
    [ ! -e "$STATE/mycnf" ]
}

@test "a database name that looks like an option is refused" {
    write_config "MYSQL_BACKUP_FLG=true" "MYSQL_DATABASE_NAME=--all-databases"
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unsupported database name"* ]]
}

@test "one failed dump exits 3 but still archives the rest" {
    write_config "MYSQL_BACKUP_FLG=true" "MYSQL_DATABASE_NAME=shop blog"
    export MYSQLDUMP_FAIL=blog
    run bash "$SCRIPT"
    [ "$status" -eq 3 ]
    [[ "$output" == *"MySQL dump failed for blog"* ]]
    [ -n "$(archives)" ]
}

# --- Uploads ----------------------------------------------------------------

@test "rclone uploads the archive and its checksum" {
    write_config "RCLONE_FLG=true" "RCLONE_NAME=gdrive" "RCLONE_FOLDER=backups"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^rclone copy .* gdrive:backups$' "$CALLS")" -eq 2 ]
}

@test "a failed rclone upload exits 3" {
    write_config "RCLONE_FLG=true" "RCLONE_NAME=gdrive"
    export RCLONE_FAIL=1
    run bash "$SCRIPT"
    [ "$status" -eq 3 ]
}

@test "FTP uses TLS by default and keeps the login off argv" {
    write_config "FTP_FLG=true" "FTP_HOST=ftp.example.com" "FTP_USER=bob" 'FTP_PASS=p"w\d' "FTP_DIR=/srv/backups/"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^curl .*--ssl-reqd .*ftp://ftp.example.com/srv/backups/$' "$CALLS"
    run grep -c 'bob' "$CALLS"
    [ "$output" = "0" ]
    # Quotes and backslashes are escaped for curl's config syntax.
    grep -qF 'user = "bob:p\"w\\d"' "$STATE/curl-stdin"
}

@test "FTP_TLS=false warns and drops --ssl-reqd" {
    write_config "FTP_FLG=true" "FTP_HOST=ftp.example.com" "FTP_USER=bob" "FTP_PASS=pw" "FTP_TLS=false"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unencrypted"* ]]
    run grep -c -- '--ssl-reqd' "$CALLS"
    [ "$output" = "0" ]
}

@test "a failed FTP upload exits 3" {
    write_config "FTP_FLG=true" "FTP_HOST=ftp.example.com" "FTP_USER=bob" "FTP_PASS=pw"
    export CURL_FAIL=1
    run bash "$SCRIPT"
    [ "$status" -eq 3 ]
}

@test "FTP_DIR with .. is refused" {
    write_config "FTP_FLG=true" "FTP_HOST=ftp.example.com" "FTP_USER=bob" "FTP_PASS=pw" "FTP_DIR=../etc"
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
}

# --- Retention --------------------------------------------------------------

make_old_files() {
    host="$(hostname | tr -cd 'A-Za-z0-9.-')"
    mkdir -p "$LOCAL"
    for f in "${host}_20200101000000.tgz.enc" "${host}_20200101000000.tgz.enc.sha256" \
        "otherhost_20200101000000.tgz.enc" "photos.tgz"; do
        touch "$LOCAL/$f"
        touch -t 202001010000 "$LOCAL/$f"
    done
}

@test "retention deletes only this host's old archives" {
    make_old_files
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$LOCAL/${host}_20200101000000.tgz.enc" ]
    [ ! -e "$LOCAL/${host}_20200101000000.tgz.enc.sha256" ]
    [ -e "$LOCAL/otherhost_20200101000000.tgz.enc" ]
    [ -e "$LOCAL/photos.tgz" ]
}

@test "retention is skipped after a failed run" {
    make_old_files
    write_config "RCLONE_FLG=true" "RCLONE_NAME=gdrive"
    export RCLONE_FAIL=1
    run bash "$SCRIPT"
    [ "$status" -eq 3 ]
    [ -e "$LOCAL/${host}_20200101000000.tgz.enc" ]
}
