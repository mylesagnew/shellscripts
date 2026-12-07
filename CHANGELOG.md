# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.0.0] - 2026-12-07

First versioned release: both tools rewritten for safety, plus tests and CI.
Includes the documentation, MIT licence and `.env.example` from PR #1.

### backup/backup.sh

#### Security

- `.env` is parsed for known keys only and never sourced. It is read from the
  script's folder, so cron works from any working directory.
- The MySQL password goes in an owner-only option file, the encryption
  passphrase on a file descriptor, and the FTP login on curl's stdin. None of
  them are visible in `ps` any more.
- tar streams straight into openssl, so an unencrypted archive is never
  written to disk.
- Each run uses a private `mktemp` folder and deletes only that. The old
  `rm -rf "$TEMPDIR"/*` would have wiped `/` if TEMPDIR was set to `/`.
- Retention deletes only this host's archives, and never after a failed run.
- FTP goes through curl with FTPS required by default (`FTP_TLS`).
- Database names that look like options are refused. Everything is owner-only
  (`umask 077`).

#### Fixed

- `MYSQL_DATABASE_NAME=db1,db2` was read as one database name. Lists now split
  on commas or spaces, with globbing off.
- `LOCALDIR` without a trailing slash produced a wrong archive path.
- "rclone/ftp not found" was logged even when the upload was disabled.
- `find -exec log` could not call the shell function, so deletions were never
  logged.
- A failed dump or upload exited 0; it now exits 3. Setup errors exit 1.
- A failed encryption left the unencrypted archive on disk.

#### Added

- `--check`, `--config`, `--help`, `--version`.
- A `.sha256` checksum beside every archive (uploaded too).
- `MYSQL_USER`, socket authentication when no password is set, and
  `--single-transaction --routines --events` dumps.
- Archives are written atomically (temp file, then rename).

### cloudshell/

#### Security

- `terraform apply -auto-approve` replaced by plan, confirm, then apply the
  saved plan. Use `--auto-approve` for pipelines.
- The cloud identity (account, subscription or project) is shown first, and
  the run stops if you are not logged in.
- Only `https://` and ssh git URLs; `GIT_ALLOW_PROTOCOL=https:ssh` covers
  submodules too.
- Terraform is installed only after checking HashiCorp's key fingerprint
  (`D55C0D1AC78A8D8126CB631CFC9CA96ACA026560`, current since 2026-09-10). On
  apt the key is scoped with `signed-by`; on rpm the key is imported before
  the repo.
- Removed `curl https://aka.ms/InstallAzureCLIDeb | sudo bash`.

#### Changed

- The three near-identical scripts are now one `deploy.sh`.
  `aws_deploy.sh`, `az_deploy.sh` and `gcp_deploy.sh` are wrappers that set
  `--cloud`, and the menu passes options through.
- AWS CloudShell (Amazon Linux) now installs with dnf or yum instead of apt.
- Options: `--repo`, `--ref`, `--dir`, `--terraform-dir`, `--ansible-dir`,
  `--inventory`, `--playbook`, `--skip-terraform`, `--skip-ansible`,
  `--no-install`.

### Repository

- 43 Bats tests; CI runs ShellCheck, then the tests on Ubuntu and macOS.
- Dependabot for actions, plus SECURITY.md, CONTRIBUTING.md, .editorconfig and
  .gitattributes.
- Removed the outdated per-folder readme files. The root README covers both
  tools.
