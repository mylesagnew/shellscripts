#!/usr/bin/env bats
#
# Tests for cloudshell/deploy.sh and its wrappers. git, terraform,
# ansible-playbook and the aws/az/gcloud CLIs are stubs (tests/stubs) that
# record their arguments, so nothing touches a real cloud or the network.

REPO="${BATS_TEST_DIRNAME}/.."
URL="https://github.com/example/infra.git"

setup() {
    T="$BATS_TEST_TMPDIR"
    STATE="$T/state"
    CALLS="$T/calls"
    export STATE CALLS
    mkdir -p "$STATE" "$T/work"
    : >"$CALLS"
    export PATH="$REPO/tests/stubs:$PATH"
    unset CLOUD_LOGGED_OUT
    D="$REPO/cloudshell"
    cd "$T/work" || return 1
}

# Run deploy.sh with stdin from /dev/null, so it never has a terminal.
deploy() { run bash "$D/deploy.sh" "$@" </dev/null; }

@test "--help and --version" {
    deploy --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--auto-approve"* ]]
    deploy --version
    [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "--cloud is required and must be known" {
    deploy --repo "$URL"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--cloud is required"* ]]
    deploy --cloud oracle --repo "$URL"
    [ "$status" -eq 1 ]
}

@test "the placeholder repo URL is refused" {
    deploy --cloud aws
    [ "$status" -eq 1 ]
    [[ "$output" == *"Set REPO_URL"* ]]
}

@test "dangerous git URLs are refused before git runs" {
    for bad in "ext::sh -c touch% /tmp/pwned" "file:///etc" "--upload-pack=touch /tmp/x" "http://github.com/a/b.git" "fd::17"; do
        deploy --cloud aws --repo "$bad"
        [ "$status" -eq 1 ]
    done
    run grep -c '^git ' "$CALLS"
    [ "$output" = "0" ]
}

@test "https, ssh:// and scp-style URLs are accepted" {
    for good in "$URL" "ssh://git@github.com/example/infra.git" "git@github.com:example/infra.git"; do
        rm -rf infra
        deploy --cloud aws --repo "$good" --auto-approve
        [ "$status" -eq 0 ]
    done
}

@test "unsafe folder names and paths are refused" {
    deploy --cloud aws --repo "$URL" --dir ..
    [ "$status" -eq 1 ]
    deploy --cloud aws --repo "$URL" --terraform-dir ../../etc
    [ "$status" -eq 1 ]
    deploy --cloud aws --repo "$URL" --playbook -e@evil.yml
    [ "$status" -eq 1 ]
}

@test "not logged in stops before anything is cloned or planned" {
    export CLOUD_LOGGED_OUT=1
    for cloud in aws azure gcp; do
        deploy --cloud "$cloud" --repo "$URL" --auto-approve
        [ "$status" -eq 1 ]
    done
    run grep -cE '^(git|terraform) ' "$CALLS"
    [ "$output" = "0" ]
}

@test "the cloud identity is shown before deploying" {
    deploy --cloud aws --repo "$URL" --auto-approve
    [[ "$output" == *"Deploying to aws: 123456789012"* ]]
    deploy --cloud gcp --repo "$URL" --auto-approve --dir infra2
    [[ "$output" == *"project my-project as ops@example.com"* ]]
}

@test "without a terminal or --auto-approve it plans but never applies" {
    deploy --cloud azure --repo "$URL"
    [ "$status" -eq 1 ]
    [[ "$output" == *"re-run with --auto-approve"* ]]
    grep -q '^terraform .* plan ' "$CALLS"
    run grep -c '^terraform .* apply' "$CALLS"
    [ "$output" = "0" ]
    run grep -c '^ansible-playbook' "$CALLS"
    [ "$output" = "0" ]
}

@test "--auto-approve applies exactly the saved plan, then runs Ansible" {
    deploy --cloud aws --repo "$URL" --auto-approve
    [ "$status" -eq 0 ]
    plan="$(sed -n 's/^terraform .* plan .*-out=\([^ ]*\).*/\1/p' "$CALLS")"
    [ -n "$plan" ]
    grep -q "^terraform -chdir=infra/terraform apply -input=false $plan$" "$CALLS"
    run grep -c 'auto-approve' "$CALLS"
    [ "$output" = "0" ]
    # Order: init, plan, apply, then ansible.
    [ "$(grep -oE '^(terraform -chdir=[^ ]* [a-z]+|ansible-playbook)' "$CALLS" | awk '{print $NF}' | tr '\n' ' ')" = "init plan apply ansible-playbook " ]
}

@test "git runs with only https and ssh allowed (submodules too)" {
    deploy --cloud aws --repo "$URL" --auto-approve
    [ "$(sort -u "$STATE/git-env")" = "GIT_ALLOW_PROTOCOL=https:ssh" ]
}

@test "an existing clone of a different repo is refused" {
    mkdir -p infra/.git
    printf 'https://github.com/someone/else.git' >infra/.git/origin
    deploy --cloud aws --repo "$URL" --auto-approve
    [ "$status" -eq 1 ]
    [[ "$output" == *"points at"* ]]
}

@test "--ref checks out that ref" {
    deploy --cloud aws --repo "$URL" --ref v1.2.0 --auto-approve
    [ "$status" -eq 0 ]
    grep -q '^git -C infra fetch --quiet origin v1.2.0$' "$CALLS"
    grep -q '^git -C infra checkout --quiet --detach FETCH_HEAD$' "$CALLS"
}

@test "--skip-terraform and --skip-ansible" {
    deploy --cloud aws --repo "$URL" --skip-terraform --skip-ansible
    [ "$status" -eq 0 ]
    run grep -cE '^(terraform|ansible-playbook) ' "$CALLS"
    [ "$output" = "0" ]
}

@test "the wrappers set --cloud and pass options through" {
    run bash "$D/aws_deploy.sh" --repo "$URL" --auto-approve </dev/null
    [ "$status" -eq 0 ]
    grep -q '^aws sts get-caller-identity' "$CALLS"
    run bash "$D/az_deploy.sh" --repo "$URL" --auto-approve --dir infra-az </dev/null
    grep -q '^az account show' "$CALLS"
    run bash "$D/gcp_deploy.sh" --repo "$URL" --auto-approve --dir infra-gcp </dev/null
    grep -q '^gcloud config get-value project' "$CALLS"
}

@test "the menu runs the chosen cloud and exits on 4" {
    run bash "$D/cs-deploy.sh" --repo "$URL" --auto-approve <<<"$(printf '9\n1\n4\n')"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Invalid option"* ]]
    grep -q '^aws sts' "$CALLS"
}
