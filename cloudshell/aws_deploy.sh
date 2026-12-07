#!/usr/bin/env bash
# aws_deploy.sh: run deploy.sh for aws. All options pass through (see: ./deploy.sh --help).
exec bash "$(dirname "$0")/deploy.sh" --cloud aws "$@"
