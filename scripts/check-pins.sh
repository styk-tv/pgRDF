#!/usr/bin/env bash
# check-pins.sh [ROOT] — fail when a build input is named by a movable tag.
#
# Checks, under ROOT (default: the repository root):
#   1. every `uses:` in .github/ that is not a local action (./...) names
#      a 40-hex commit;
#   2. every `# syntax=` and `FROM` line in compose/*.Containerfile carries
#      an @sha256 digest;
#   3. every `image:` in compose/compose.yml carries a digest, except the
#      postgres service, whose tag follows PG_MAJOR (see compose.yml);
#   4. the postgres image the release gate boots (oci-publish.yml
#      PG_BASE_IMAGE) and the one CI's compose job runs (ci.yml PG_IMAGE)
#      are pinned, and to the same digest.
#
# Runs in CI (.github/workflows/audit.yml, job `pins`). Exit 0 = all pinned.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT"
fail=0

bad=$(grep -rnE '^\s*(- )?uses:\s' .github \
  | grep -vE 'uses:\s+\./' \
  | grep -vE 'uses:\s+[^@[:space:]]+@[0-9a-f]{40}(\s|$)' || true)
if [ -n "$bad" ]; then
  echo "actions not pinned to a commit:"; echo "$bad"; fail=1
fi

bad=$(grep -nE '^(# syntax=|FROM )' compose/*.Containerfile \
  | grep -vE '@sha256:[0-9a-f]{64}' || true)
if [ -n "$bad" ]; then
  echo "Containerfile images without a digest:"; echo "$bad"; fail=1
fi

bad=$(grep -nE '^\s*image:\s' compose/compose.yml \
  | grep -vF 'postgres:${PG_MAJOR' \
  | grep -vE '@sha256:[0-9a-f]{64}' || true)
if [ -n "$bad" ]; then
  echo "compose images without a digest:"; echo "$bad"; fail=1
fi

gate=$(sed -n 's/^  PG_BASE_IMAGE: *//p' .github/workflows/oci-publish.yml)
ci=$(sed -n 's/^ *PG_IMAGE: *//p' .github/workflows/ci.yml)
re='^docker\.io/library/postgres:[^@]+@sha256:[0-9a-f]{64}$'
if ! [[ "$gate" =~ $re ]]; then
  echo "oci-publish.yml PG_BASE_IMAGE is not pinned: '${gate}'"; fail=1
fi
if ! [[ "$ci" =~ $re ]]; then
  echo "ci.yml PG_IMAGE is not pinned: '${ci}'"; fail=1
fi
if [ "$gate" != "$ci" ]; then
  echo "release gate and CI run different postgres images:"
  echo "  oci-publish.yml PG_BASE_IMAGE=${gate}"
  echo "  ci.yml          PG_IMAGE=${ci}"
  fail=1
fi

if [ "$fail" -eq 0 ]; then
  echo "check-pins: actions, Containerfile bases, compose images and the postgres pins are pinned"
fi
exit "$fail"
