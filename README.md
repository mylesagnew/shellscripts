# Shell scripts

[![CI](https://github.com/mylesagnew/shellscripts/actions/workflows/ci.yml/badge.svg)](https://github.com/mylesagnew/shellscripts/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Bash 3.2+](https://img.shields.io/badge/bash-3.2%2B-4EAA25?logo=gnu-bash&logoColor=white)

Two small Bash tools for people who run servers and cloud accounts:

| Tool | What it does |
|---|---|
| **[`backup/backup.sh`](#backup)** | Encrypted backups of files and MySQL to a local folder, with retention and optional upload via rclone or FTPS |
| **[`cloudshell/`](#cloudshell-deploy)** | Clones your Terraform and Ansible repo and deploys it from AWS CloudShell, Azure Cloud Shell or Google Cloud Shell, showing you the plan before it applies anything |

Both keep secrets off the command line, never `source` their config, fail loudly with useful exit codes, and are covered by tests in CI on Linux and macOS.

---

## Backup

`backup.sh` archives the paths you list (and optional MySQL dumps), encrypts the archive with AES-256, writes a SHA-256 checksum next to it, and keeps a set number of days of this host's archives. It can also copy each new archive to an rclone remote or an FTPS server.

### Quick start

```bash
cd backup
cp .env.example .env
chmod 600 .env && sudo chown root:root .env
$EDITOR .env               # BACKUP_ITEMS, BACKUPPASS, LOCALDIR, ...
sudo ./backup.sh --check   # validate settings and tools; backs up nothing
sudo ./backup.sh           # run a backup
```

Requirements: bash 3.2+, `tar`, `gzip`, `openssl` (1.1.1+, for `-pbkdf2`), `find`, and `sha256sum` or `shasum`. Add `mysqldump` for MySQL/MariaDB, `rclone` for rclone uploads, and `curl` for FTP.

### Options

```text
sudo ./backup.sh [options]

  -c, --config FILE  Read settings from FILE (default: .env next to this script)
      --check        Validate the settings and tools, show the plan, back up nothing
  -h, --help         Show this help
  -V, --version      Show the version
```

### Settings (`.env`)

| Setting | Default | Purpose |
|---|---|---|
| `BACKUP_ITEMS` | — | Absolute paths to archive, separated by spaces or commas. Each must exist. |
| `LOCALDIR` | `/opt/backups` | Where archives go |
| `TEMPDIR` | `/opt/backups/temp` | Parent folder for this run's private temp folder (MySQL dumps) |
| `LOGFILE` | `/opt/backups/backup.log` | Log file (owner-only) |
| `LOCALAGEDAILIES` | `7` | Days of this host's archives to keep |
| `ENCRYPTFLG`, `BACKUPPASS` | `true`, — | Encrypt, and the passphrase. Keep a copy of the passphrase off the server. |
| `MYSQL_BACKUP_FLG` | `false` | Dump MySQL/MariaDB too |
| `MYSQL_USER`, `MYSQL_ROOT_PASSWORD` | `root`, empty | Login. Empty password = socket authentication. |
| `MYSQL_BACKUP_ALL`, `MYSQL_DATABASE_NAME` | `false`, empty | All databases, or a list. An empty list also means all. |
| `RCLONE_FLG`, `RCLONE_NAME`, `RCLONE_FOLDER` | `false` | Copy to an rclone remote (Drive, S3, B2, SFTP, …) |
| `FTP_FLG`, `FTP_HOST`, `FTP_USER`, `FTP_PASS`, `FTP_DIR` | `false` | Copy to an FTP server |
| `FTP_TLS` | `true` | Require FTPS. `false` sends the login and data in clear. |

### Output

```text
/opt/backups/web01_20261207023000.tgz.enc          # the archive (0600)
/opt/backups/web01_20261207023000.tgz.enc.sha256   # its checksum
```

Exit codes: `0` success, `1` error (nothing was backed up), `2` bad option, `3` partial (an archive was made, but a MySQL dump or an upload failed). Any non-zero exit means old archives were not pruned.

### Schedule it

```cron
30 2 * * * /opt/shellscripts/backup/backup.sh >/dev/null
```

Errors go to stderr, so cron emails you only when something goes wrong. The full log is in `LOGFILE`.

### Restore

```bash
sha256sum -c web01_20261207023000.tgz.enc.sha256
openssl enc -d -aes256 -pbkdf2 -iter 100000 -md sha256 -in web01_20261207023000.tgz.enc -out restore.tgz
tar -tzf restore.tgz             # look before you extract
mkdir restore && tar -xzf restore.tgz -C restore
```

Archives made by older versions of the script decrypt with the same command. MySQL dumps are inside the archive as `<db>_<timestamp>.sql`. Load them with `mysql < file.sql`.

**Test a restore regularly.** A backup you've never restored is a hope, not a backup.

### Security

| Risk | What the script does |
|---|---|
| Passwords readable via `ps` | MySQL reads an owner-only option file, openssl reads the passphrase from a file descriptor, and curl reads the FTP login from stdin. None of them go in argv. |
| Config file containing code | Parsed for known keys only and never sourced. Unknown keys get a warning, and a group- or world-readable file gets a warning too. |
| Unencrypted archive on disk | tar streams straight into openssl, so no plaintext archive is written to `LOCALDIR` |
| Misconfigured `TEMPDIR` (for example `/`) | Each run uses its own `mktemp` folder inside `TEMPDIR` and deletes only that folder. The old version ran `rm -rf "$TEMPDIR"/*`. |
| Retention deleting the wrong files | Only `<this-host>_<timestamp>.tgz*` files are deleted, and never after a failed run |
| A database name read as an option | Names must match `[A-Za-z0-9_$-]` and can't start with `-` |
| Half-written archives | Written to a `.partial` file and renamed only on success |
| Plaintext FTP | FTPS is required by default |
| A silent failure | Every failed dump or upload makes the exit code non-zero |

Known limits: MySQL dumps sit unencrypted in the private temp folder (mode `0700`) until the archive is built. Paths in `BACKUP_ITEMS` can't contain spaces. Encryption protects the archive's contents, not its name or size.

---

## Cloudshell deploy

`deploy.sh` clones a repo that holds your Terraform and Ansible code, then runs `terraform plan`. It applies that exact plan once you confirm, and then runs your Ansible playbook. `aws_deploy.sh`, `az_deploy.sh` and `gcp_deploy.sh` are shortcuts that set `--cloud`, and `cs-deploy.sh` is a menu over all three.

Your repo needs this layout (change it with the options below):

```text
your-repo/
├── terraform/        # *.tf
└── ansible/
    ├── inventory
    └── main.yml
```

### Quick start

```bash
cd cloudshell
./aws_deploy.sh --repo https://github.com/you/infra.git     # or az_deploy.sh, gcp_deploy.sh
./cs-deploy.sh --repo https://github.com/you/infra.git      # menu
```

What happens:

1. **Shows the account, subscription or project** you're logged in to (`aws sts get-caller-identity`, `az account show`, `gcloud config`), and stops if you aren't logged in.
2. Installs Terraform and Ansible if they're missing (skip with `--no-install`). Terraform comes only from HashiCorp's repo, after its signing key fingerprint (`D55C 0D1A C78A 8D81 26CB 631C FC9C A96A CA02 6560`) is checked.
3. Clones or updates the repo. It refuses a folder that already belongs to another repo.
4. Runs `terraform init` and `terraform plan -out=…`, **asks you to type `yes`**, and then applies that saved plan.
5. Runs `ansible-playbook -i inventory main.yml`.

### Options

```text
./deploy.sh --cloud aws|azure|gcp [options]

  --repo URL            Git repo (https:// or ssh). Default: REPO_URL at the top of deploy.sh
  --ref REF             Branch, tag or commit to check out
  --dir NAME            Local folder for the clone (default: the repo name)
  --terraform-dir DIR   Terraform folder in the repo (default: terraform)
  --ansible-dir DIR     Ansible folder in the repo (default: ansible)
  --inventory FILE      Inventory in the Ansible folder (default: inventory)
  --playbook FILE       Playbook in the Ansible folder (default: main.yml)
  --auto-approve        Apply without asking (pipelines only; be sure)
  --skip-terraform      Do not run Terraform
  --skip-ansible        Do not run Ansible
  --no-install          Report missing tools instead of installing them
```

Without a terminal and without `--auto-approve`, it plans and stops. It never applies a plan nobody has seen.

### Notes per cloud

| | Preinstalled | Installing missing tools |
|---|---|---|
| AWS CloudShell (Amazon Linux) | aws CLI | Terraform from HashiCorp's rpm repo via `dnf`; Ansible via `dnf` or `pip --user` |
| Azure Cloud Shell | az CLI, Terraform | No `sudo`. Anything missing is installed with `pip --user`, or the script tells you what to install. |
| Google Cloud Shell (Debian) | gcloud CLI, Terraform | Terraform from HashiCorp's apt repo; Ansible via `apt` |

Cloud Shell home folders persist between sessions, so the clone and anything installed with `pip --user` survive. Packages installed system-wide do not.

### Security

| Risk | What the script does |
|---|---|
| Deploying to the wrong account | Prints the identity first, and stops if you're not logged in |
| Unreviewed changes | `plan`, then confirm, then apply the saved plan. The old scripts ran `apply -auto-approve`. |
| Malicious git URLs | Only `https://` and ssh are accepted, and `GIT_ALLOW_PROTOCOL=https:ssh` also covers submodules. `ext::`, `file://` and option-looking URLs are refused. |
| Tampered Terraform package | HashiCorp's key fingerprint is checked before apt or rpm trusts it. On apt the key is scoped to HashiCorp's repo only (`signed-by`), not trusted for every repo. |
| Secrets in the plan file | The plan lives in a private temp folder that is deleted on exit |
| `curl \| sudo bash` | Gone. The old `az_deploy.sh` piped the Azure CLI installer into a root shell. |

---

## Upgrading from the old scripts

- **backup:** `.env` is now parsed, not sourced, and is read from the script's folder rather than your current one. Lists may use commas, which fixes `MYSQL_DATABASE_NAME=db1,db2` being read as one name. Runs exit `3` when a dump or upload fails. FTP now uses curl, with FTPS required by default; set `FTP_TLS=false` for a plain-FTP server.
- **cloudshell:** the scripts now confirm before `terraform apply`; pass `--auto-approve` to keep the old behaviour in automation. Pass `--repo` instead of editing each script, because the three copies are now one `deploy.sh`.

## Development

```bash
shellcheck -x backup/*.sh cloudshell/*.sh tests/*.bats
bats tests/
```

The tests run real `tar`, `gzip` and `openssl`, so an encrypted backup is round-tripped through the restore command above. MySQL, rclone, curl, git, Terraform, Ansible and the cloud CLIs are stubs in `tests/stubs/` that record what they were called with. CI runs everything on Ubuntu (bash 5, GNU tar) and macOS (bash 3.2, BSD tar). See [CONTRIBUTING.md](CONTRIBUTING.md).

Neither tool has been run end to end in this repo's CI against a real MySQL server, rclone remote, FTP server or cloud account. If you do, please report how it went.

## Licence

MIT. See [LICENSE](LICENSE). Report security problems privately: see [SECURITY.md](SECURITY.md).
