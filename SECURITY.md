# Security policy

## Supported versions

Only the latest commit on `main` gets fixes.

## Reporting a vulnerability

Please report privately through
[GitHub security advisories](https://github.com/mylesagnew/shellscripts/security/advisories/new),
not a public issue. Include the script, its version (`--version`), what you
ran, and what happened. You should get a reply within a week.

## In scope

- `backup/backup.sh`: secret handling (argv, config parsing, file modes),
  encryption, temporary files, retention deleting the wrong files, and anything
  that makes a failed backup look successful.
- `cloudshell/`: git URL handling, tool installation and key checks, and
  anything that applies Terraform changes without the operator's confirmation.

## Out of scope

Terraform, Ansible, rclone, OpenSSL, MySQL and the cloud CLIs themselves, and
the security of the host or cloud account the scripts run in.
