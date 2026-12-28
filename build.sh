#!/bin/zsh
# Builds Zwoop.app, installs it into /Applications and restarts it.
set -euo pipefail
cd "$(dirname "$0")"

scripts/bundle.sh
pkill -x Zwoop && sleep 1 || true
rm -rf /Applications/Zwoop.app ~/Applications/Zwoop.app
cp -R build/Zwoop.app /Applications/
open /Applications/Zwoop.app
echo "Installed /Applications/Zwoop.app"
