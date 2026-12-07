#!/usr/bin/env bash
#
# deploy.sh: clone a repo of Terraform and Ansible code and run it from AWS
# CloudShell, Azure Cloud Shell or Google Cloud Shell.
#
# https://github.com/mylesagnew/shellscripts
#
# aws_deploy.sh, az_deploy.sh and gcp_deploy.sh call this with --cloud set, and
# cs-deploy.sh offers them as a menu.
#
# Safety, in the order it happens:
#   1. Shows which cloud account, subscription or project you are logged in to,
#      and stops if you are not logged in.
#   2. Clones only https:// or ssh git URLs. Git transports such as ext:: can
#      run commands, so they are refused, submodules included.
#   3. Installs Terraform only from HashiCorp's repo, after checking its signing
#      key fingerprint.
#   4. Runs `terraform plan` and applies exactly that plan, and only after you
#      type "yes" (or pass --auto-approve). The old scripts ran apply -auto-approve.

SCRIPT_VERSION="1.0.0"

# Defaults. Edit these, or override them with the options below.
REPO_URL="https://github.com/your_username/your_repo.git"
REPO_REF=""                 # branch, tag or commit; empty = the default branch
TERRAFORM_DIR="terraform"   # folder in the repo with the Terraform code
ANSIBLE_DIR="ansible"       # folder in the repo with the Ansible code
ANSIBLE_INVENTORY="inventory"
ANSIBLE_PLAYBOOK="main.yml"

# HashiCorp's package-signing key, as published at
# https://www.hashicorp.com/en/trust/security (current since 2026-09-10).
HASHICORP_KEY_URL="https://apt.releases.hashicorp.com/gpg"
HASHICORP_KEY_FPR="D55C0D1AC78A8D8126CB631CFC9CA96ACA026560"

CLOUD=""
CLONE_DIR=""
AUTO_APPROVE=0
SKIP_TERRAFORM=0
SKIP_ANSIBLE=0
NO_INSTALL=0
WORK_DIR=""
PLAN_FILE=""

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $(basename "$0") --cloud aws|azure|gcp [options]

Clone a repo, run 'terraform plan', apply it after you confirm, then run Ansible.

Options:
      --cloud NAME          aws, azure or gcp (required; the wrappers set it)
      --repo URL            Git repo to clone (https:// or ssh). Default: REPO_URL in this file
      --ref REF             Branch, tag or commit to check out
      --dir NAME            Local folder for the clone (default: the repo name)
      --terraform-dir DIR   Terraform folder inside the repo (default: $TERRAFORM_DIR)
      --ansible-dir DIR     Ansible folder inside the repo (default: $ANSIBLE_DIR)
      --inventory FILE      Inventory inside the Ansible folder (default: $ANSIBLE_INVENTORY)
      --playbook FILE       Playbook inside the Ansible folder (default: $ANSIBLE_PLAYBOOK)
      --auto-approve        Apply the plan without asking (for pipelines; be sure)
      --skip-terraform      Do not run Terraform
      --skip-ansible        Do not run Ansible
      --no-install          Do not install missing tools; just report them
  -h, --help                Show this help
  -V, --version             Show the version
EOF
}

need_value() { [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value"; }

parse_args() {
    while (($#)); do
        case "$1" in
        --cloud) need_value "$@"; CLOUD="$2"; shift ;;
        --repo) need_value "$@"; REPO_URL="$2"; shift ;;
        --ref) need_value "$@"; REPO_REF="$2"; shift ;;
        --dir) need_value "$@"; CLONE_DIR="$2"; shift ;;
        --terraform-dir) need_value "$@"; TERRAFORM_DIR="$2"; shift ;;
        --ansible-dir) need_value "$@"; ANSIBLE_DIR="$2"; shift ;;
        --inventory) need_value "$@"; ANSIBLE_INVENTORY="$2"; shift ;;
        --playbook) need_value "$@"; ANSIBLE_PLAYBOOK="$2"; shift ;;
        --auto-approve) AUTO_APPROVE=1 ;;
        --skip-terraform) SKIP_TERRAFORM=1 ;;
        --skip-ansible) SKIP_ANSIBLE=1 ;;
        --no-install) NO_INSTALL=1 ;;
        -h | --help) usage; exit 0 ;;
        -V | --version) printf '%s\n' "$SCRIPT_VERSION"; exit 0 ;;
        *) die "Unknown option: $1 (see --help)" ;;
        esac
        shift
    done
}

# A path inside the repo: relative, no "..", no leading "-".
safe_rel_path() { [[ "$1" =~ ^[A-Za-z0-9._][A-Za-z0-9._/-]*$ && "$1" != *..* ]]; }

validate_args() {
    case "$CLOUD" in
    aws | azure | gcp) ;;
    "") die "--cloud is required (aws, azure or gcp)." ;;
    *) die "Unknown cloud: $CLOUD (use aws, azure or gcp)." ;;
    esac

    [[ "$REPO_URL" != *your_username/your_repo* ]] ||
        die "Set REPO_URL at the top of deploy.sh, or pass --repo."
    # https://host/path, ssh://..., or git@host:path. Nothing else: transports
    # like ext:: or file:: can run commands or read local files.
    if [[ ! "$REPO_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/[^[:space:]]+$ &&
        ! "$REPO_URL" =~ ^ssh://[^[:space:]]+$ &&
        ! "$REPO_URL" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._/~-][^[:space:]]*$ ]]; then
        die "Unsupported repo URL: $REPO_URL (use https:// or ssh)."
    fi

    if [[ -z "$CLONE_DIR" ]]; then
        CLONE_DIR="$(basename "$REPO_URL")"
        CLONE_DIR="${CLONE_DIR%.git}"
    fi
    [[ "$CLONE_DIR" =~ ^[A-Za-z0-9._-]+$ && "$CLONE_DIR" != "." && "$CLONE_DIR" != ".." && "$CLONE_DIR" != -* ]] ||
        die "Unsupported clone folder name: $CLONE_DIR (use --dir)."

    if [[ -n "$REPO_REF" ]]; then
        [[ "$REPO_REF" =~ ^[A-Za-z0-9._/][A-Za-z0-9._/-]*$ ]] || die "Unsupported --ref: $REPO_REF"
    fi
    local v
    for v in TERRAFORM_DIR ANSIBLE_DIR ANSIBLE_INVENTORY ANSIBLE_PLAYBOOK; do
        safe_rel_path "${!v}" || die "$v must be a relative path inside the repo (got '${!v}')."
    done
}

###############################################################################
# Cloud identity
###############################################################################

# Show who and where you are deploying as, before anything changes.
show_identity() {
    local who
    case "$CLOUD" in
    aws)
        command -v aws >/dev/null 2>&1 || die "The aws CLI is not installed."
        who="$(aws sts get-caller-identity --query '[Account,Arn]' --output text 2>/dev/null)" ||
            die "Not logged in to AWS (aws sts get-caller-identity failed)."
        ;;
    azure)
        command -v az >/dev/null 2>&1 || die "The az CLI is not installed."
        who="$(az account show --query '[name,id,user.name]' --output tsv 2>/dev/null | tr '\n' ' ')" ||
            die "Not logged in to Azure (run: az login)."
        ;;
    gcp)
        command -v gcloud >/dev/null 2>&1 || die "The gcloud CLI is not installed."
        who="$(gcloud config get-value project 2>/dev/null)"
        [[ -n "$who" && "$who" != "(unset)" ]] || die "No Google Cloud project is set (run: gcloud config set project ID)."
        who="project $who as $(gcloud config get-value account 2>/dev/null)"
        ;;
    esac
    info "Deploying to $CLOUD: $who"
}

###############################################################################
# Tools
###############################################################################

# True if this shell can run commands as root (as root, or with passwordless
# sudo). Azure Cloud Shell has neither.
can_root() {
    [[ "$(id -u)" -eq 0 ]] || { command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; }
}

as_root() {
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

# Download HashiCorp's signing key and check its fingerprint before trusting it.
fetch_hashicorp_key() {
    local out="$1" home fpr
    curl --proto '=https' --tlsv1.2 -fsSL -o "$out" "$HASHICORP_KEY_URL" || die "Could not download $HASHICORP_KEY_URL"
    home="$(mktemp -d)"
    fpr="$(GNUPGHOME="$home" gpg --batch --quiet --with-colons --show-keys "$out" 2>/dev/null |
        awk -F: '$1 == "fpr" { print $10; exit }')" || true
    rm -rf "$home"
    [[ "$fpr" == "$HASHICORP_KEY_FPR" ]] ||
        die "HashiCorp's signing key fingerprint is '${fpr:-unreadable}', expected $HASHICORP_KEY_FPR. Not trusting it."
    info "HashiCorp signing key verified ($HASHICORP_KEY_FPR)."
}

install_terraform() {
    local key="$WORK_DIR/hashicorp.asc" codename arch
    can_root || die "Terraform is missing and installing it needs root (no sudo here). Install it yourself: https://developer.hashicorp.com/terraform/install"
    if command -v apt-get >/dev/null 2>&1; then
        info "Installing Terraform from HashiCorp's apt repo"
        fetch_hashicorp_key "$key"
        # Read, not sourced: os-release is data.
        codename="$(sed -n 's/^VERSION_CODENAME=["]\{0,1\}\([a-z]*\)["]\{0,1\}$/\1/p' /etc/os-release 2>/dev/null | head -n 1)"
        [[ "$codename" =~ ^[a-z]+$ ]] || die "Cannot tell this system's release codename."
        arch="$(dpkg --print-architecture)"
        # Trusted for HashiCorp's repo only (signed-by), not for every repo.
        gpg --batch --yes --dearmor -o "$WORK_DIR/hashicorp.gpg" "$key"
        as_root install -m 0644 "$WORK_DIR/hashicorp.gpg" /usr/share/keyrings/hashicorp-archive-keyring.gpg
        printf 'deb [arch=%s signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com %s main\n' \
            "$arch" "$codename" >"$WORK_DIR/hashicorp.list"
        as_root install -m 0644 "$WORK_DIR/hashicorp.list" /etc/apt/sources.list.d/hashicorp.list
        as_root apt-get update -q
        as_root apt-get install -y -q terraform
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        local pm
        pm="$(command -v dnf >/dev/null 2>&1 && echo dnf || echo yum)"
        info "Installing Terraform from HashiCorp's rpm repo ($pm)"
        # Import the verified key first, so the package manager never trusts
        # an unchecked key on its own.
        fetch_hashicorp_key "$key"
        as_root rpm --import "$key"
        curl --proto '=https' --tlsv1.2 -fsSL -o "$WORK_DIR/hashicorp.repo" \
            https://rpm.releases.hashicorp.com/AmazonLinux/hashicorp.repo || die "Could not download the HashiCorp repo file."
        as_root install -m 0644 "$WORK_DIR/hashicorp.repo" /etc/yum.repos.d/hashicorp.repo
        as_root "$pm" install -y terraform
    else
        die "No apt-get, dnf or yum here. Install Terraform yourself: https://developer.hashicorp.com/terraform/install"
    fi
}

install_ansible() {
    if can_root; then
        if command -v apt-get >/dev/null 2>&1 && as_root apt-get install -y -q ansible; then
            return 0
        fi
        if command -v dnf >/dev/null 2>&1 && as_root dnf install -y ansible-core; then
            return 0
        fi
    fi
    # No root (Azure Cloud Shell) or no package: install for this user only.
    info "Installing ansible-core for this user with pip"
    python3 -m pip install --user --quiet ansible-core ||
        die "Could not install Ansible. Install it yourself: https://docs.ansible.com/ansible/latest/installation_guide/"
    export PATH="$HOME/.local/bin:$PATH"
}

ensure_tools() {
    command -v git >/dev/null 2>&1 || die "git is required."
    if ((!SKIP_TERRAFORM)) && ! command -v terraform >/dev/null 2>&1; then
        ((NO_INSTALL)) && die "Terraform is not installed (and --no-install was given)."
        install_terraform
    fi
    if ((!SKIP_ANSIBLE)) && ! command -v ansible-playbook >/dev/null 2>&1; then
        ((NO_INSTALL)) && die "Ansible is not installed (and --no-install was given)."
        install_ansible
    fi
}

###############################################################################
# Repo, Terraform, Ansible
###############################################################################

sync_repo() {
    # Refuse dangerous transports for the clone and for any submodules.
    export GIT_ALLOW_PROTOCOL="https:ssh"
    if [[ -d "$CLONE_DIR/.git" ]]; then
        local origin
        origin="$(git -C "$CLONE_DIR" remote get-url origin 2>/dev/null)" || true
        [[ "$origin" == "$REPO_URL" ]] ||
            die "$CLONE_DIR already exists but points at '$origin', not $REPO_URL. Move it or use --dir."
        info "Updating $CLONE_DIR"
        git -C "$CLONE_DIR" fetch --quiet --prune origin
        if [[ -z "$REPO_REF" ]]; then git -C "$CLONE_DIR" pull --quiet --ff-only; fi
    elif [[ -e "$CLONE_DIR" ]]; then
        die "$CLONE_DIR exists and is not a git clone. Move it or use --dir."
    else
        info "Cloning $REPO_URL into $CLONE_DIR"
        git clone --quiet -- "$REPO_URL" "$CLONE_DIR"
    fi
    if [[ -n "$REPO_REF" ]]; then
        git -C "$CLONE_DIR" fetch --quiet origin "$REPO_REF"
        git -C "$CLONE_DIR" checkout --quiet --detach FETCH_HEAD
    fi
    info "At commit $(git -C "$CLONE_DIR" rev-parse --short HEAD)"
}

confirm_apply() {
    ((AUTO_APPROVE)) && return 0
    [[ -t 0 ]] || die "No terminal to confirm the plan. Review it, then re-run with --auto-approve."
    local answer
    read -r -p "Apply this plan to $CLOUD? Type 'yes' to continue: " answer
    [[ "$answer" == "yes" ]] || die "Not applied. Nothing was changed."
}

run_terraform() {
    ((SKIP_TERRAFORM)) && return 0
    local dir="$CLONE_DIR/$TERRAFORM_DIR"
    [[ -d "$dir" ]] || die "Terraform folder not found: $dir"
    # Plan files can hold secrets, so the plan lives in the private work dir.
    PLAN_FILE="$WORK_DIR/tfplan"
    info "terraform init"
    terraform -chdir="$dir" init -input=false
    info "terraform plan"
    terraform -chdir="$dir" plan -input=false -out="$PLAN_FILE"
    confirm_apply
    info "terraform apply (the plan above, unchanged)"
    terraform -chdir="$dir" apply -input=false "$PLAN_FILE"
}

run_ansible() {
    ((SKIP_ANSIBLE)) && return 0
    local dir="$CLONE_DIR/$ANSIBLE_DIR"
    [[ -f "$dir/$ANSIBLE_PLAYBOOK" ]] || die "Playbook not found: $dir/$ANSIBLE_PLAYBOOK"
    info "ansible-playbook -i $ANSIBLE_INVENTORY $ANSIBLE_PLAYBOOK"
    (cd "$dir" && ansible-playbook -i "$ANSIBLE_INVENTORY" "$ANSIBLE_PLAYBOOK")
}

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then rm -rf "$WORK_DIR"; fi
}

main() {
    set -Eeuo pipefail
    parse_args "$@"
    validate_args
    trap cleanup EXIT
    WORK_DIR="$(umask 077 && mktemp -d)"
    show_identity
    ensure_tools
    sync_repo
    run_terraform
    run_ansible
    info "Deployment complete."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
