#!/bin/bash
# verify_hook.sh — is the pre-commit gate ACTUALLY in force in this clone?
#
# install.sh's output promises this script exists, and `core.hooksPath` is a PER-CLONE git config,
# not a tracked setting: a fresh clone has the hook file but not the wiring, so the guard is absent
# and every commit still looks normal. That is the same shape as the defect the hook exists to stop
# — a protection whose absence is silent.
#
# Distinguishes three states deliberately:
#   in force        -> hooksPath is port/hooks and the hook is executable
#   NOT INSTALLED   -> hooksPath unset. Expected in a fresh clone. Reported, not failed.
#   MISCONFIGURED   -> hooksPath set to something else, or the hook is not executable. That is a
#                      real error: someone believes they have a gate and does not.
#
#   bash port/hooks/verify_hook.sh
set +e
cd "$(git rev-parse --show-toplevel 2>/dev/null)" 2>/dev/null || {
  echo "  [SKIP] not a git repository — no hook to verify"; exit 0; }
HP=$(git config core.hooksPath)
if [ -z "$HP" ]; then
  echo "  [INFO] pre-commit gate NOT INSTALLED in this clone (core.hooksPath unset)."
  echo "         This is expected on a fresh clone. Install it: bash port/hooks/install.sh"
  exit 0
fi
if [ "$HP" != "port/hooks" ]; then
  echo "  [FAIL] core.hooksPath is '$HP', not 'port/hooks' — the tracked gate is NOT the one git runs"
  exit 1
fi
if [ ! -x port/hooks/pre-commit ]; then
  echo "  [FAIL] core.hooksPath points at port/hooks but pre-commit is not executable — git will"
  echo "         silently run nothing and every commit will look gated when it is not"
  exit 1
fi
echo "  [ OK ] pre-commit gate in force (core.hooksPath=port/hooks, hook executable)"
exit 0
