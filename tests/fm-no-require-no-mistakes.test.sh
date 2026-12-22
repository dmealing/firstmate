#!/usr/bin/env bash
# Regression guard ensuring this fork does not reintroduce the inherited
# require-no-mistakes workflow on an upstream sync.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

workflows_dir="$ROOT/.github/workflows"
[ -d "$workflows_dir" ] || fail "expected workflows directory at $workflows_dir"

found=
for f in "$workflows_dir"/*; do
  [ -f "$f" ] || continue
  if grep -Fq 'require-no-mistakes' "$f"; then
    found="${found:+$found, }${f##*/}"
  fi
done

if [ -n "$found" ]; then
  fail "workflow(s) under .github/workflows use require-no-mistakes ($found): this fork removed the check on purpose, and an upstream sync must not bring it back"
fi

pass "no workflow under .github/workflows uses require-no-mistakes"
