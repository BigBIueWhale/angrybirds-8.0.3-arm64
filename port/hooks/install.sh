#!/bin/bash
# install.sh — point git at the TRACKED hooks directory.
#
# `.git/hooks` is not version-controlled, so a hook placed there disappears on a fresh clone and its
# absence is silent — the guard would be gone and every commit would look normal. `core.hooksPath`
# makes the tracked directory authoritative instead.
#
#   bash port/hooks/install.sh
set -e
ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"
git config core.hooksPath port/hooks
chmod +x port/hooks/pre-commit
echo "core.hooksPath = $(git config core.hooksPath)"
echo "installed: $(ls port/hooks/pre-commit)"
echo "NOTE: this is a per-clone git config, not a tracked setting — a fresh clone must run this"
echo "      script again. verify_hook.sh checks that it is actually in force."
