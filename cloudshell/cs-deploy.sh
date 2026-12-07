#!/usr/bin/env bash
#
# cs-deploy.sh: menu for deploy.sh. Any options you give are passed on, for
# example: ./cs-deploy.sh --repo https://github.com/me/infra.git
#
# Each choice runs deploy.sh, which shows the cloud account it will use, runs
# terraform plan, and asks before it applies anything.

set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"

show_menu() {
    echo "============================"
    echo " Cloudshell Deployment Menu "
    echo "============================"
    echo "1. AWS Deployment"
    echo "2. Azure Deployment"
    echo "3. GCP Deployment"
    echo "4. Exit"
    printf 'Please choose an option [1-4]: '
}

while true; do
    show_menu
    read -r choice || exit 0
    case "$choice" in
    1) cloud=aws ;;
    2) cloud=azure ;;
    3) cloud=gcp ;;
    4)
        echo "Exiting..."
        exit 0
        ;;
    *)
        echo "Invalid option, please select between 1 and 4."
        continue
        ;;
    esac
    # A failed deployment returns to the menu instead of closing it.
    bash "$DIR/deploy.sh" --cloud "$cloud" "$@" || echo "Deployment for $cloud failed (see the error above)."
done
