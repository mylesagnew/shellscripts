# Contributing

Thanks for helping. These are small scripts that run as root or against real
cloud accounts, so the bar is **simple, readable, and safe to run**.

## Ground rules

- Plain Bash that runs on **bash 3.2** (stock macOS) and up: no associative
  arrays, `mapfile`, `${var,,}`, or `readonly` arrays, and guard empty-array
  expansions.
- No secret on a command line, in a log line, or in an error message.
- Never `source` or `eval` config or anything downloaded.
- Download over HTTPS only, and verify what you trust (fingerprint or hash).
- Failures must reach the exit code. Never turn a failure into exit 0.
- Nothing destructive without the operator seeing it first (`terraform plan`
  before apply; retention only after a successful run).
- New behaviour needs a Bats test. New flags or settings need a line in
  `--help`, `.env.example` and the README.

## Before you open a pull request

```bash
shellcheck -x backup/*.sh cloudshell/*.sh tests/*.bats   # must be clean
bats tests/                                               # must pass
```

Install the tools with `apt-get install shellcheck bats` or
`brew install shellcheck bats-core`. The tests stub every external service
(`tests/stubs/`), so they need no credentials.

If you change how a real service is called (MySQL, rclone, FTP, a cloud CLI,
Terraform), please also try it for real once, and say so in the PR.

## Commits

Small, focused commits. Add your change under `[Unreleased]` in `CHANGELOG.md`.
