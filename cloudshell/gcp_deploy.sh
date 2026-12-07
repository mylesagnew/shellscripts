#!/usr/bin/env bash
# gcp_deploy.sh: run deploy.sh for gcp. All options pass through (see: ./deploy.sh --help).
exec bash "$(dirname "$0")/deploy.sh" --cloud gcp "$@"
