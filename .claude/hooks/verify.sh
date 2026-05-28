#!/usr/bin/env bash
# Stop hook: runs Pint (auto-fixes style on changed files) and PHPStan
# (static analysis) when Claude Code finishes a turn.
#
# Exits 2 on failure so Claude Code's asyncRewake wakes the model with the
# output, giving it a chance to fix what the tools flagged before stopping.
set -u

cd "$CLAUDE_PROJECT_DIR" || exit 0

fail=0

pint_out=$(vendor/bin/pint --dirty --format agent 2>&1) || fail=1
phpstan_out=$(vendor/bin/phpstan analyse app bootstrap config database lang routes --no-progress 2>&1) || fail=1

if [ "$fail" -eq 1 ]; then
  echo "=== Pint ==="
  echo "$pint_out"
  echo
  echo "=== PHPStan ==="
  echo "$phpstan_out"
  exit 2
fi

exit 0
