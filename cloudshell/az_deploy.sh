#!/usr/bin/env bash
# az_deploy.sh: run deploy.sh for azure. All options pass through (see: ./deploy.sh --help).
exec bash "$(dirname "$0")/deploy.sh" --cloud azure "$@"
