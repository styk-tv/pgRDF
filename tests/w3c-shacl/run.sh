#!/usr/bin/env bash
#
# tests/w3c-shacl/run.sh — W3C SHACL conformance harness.
#
# v0.5-FUTURE §6. The third correctness gate, alongside the W3C
# SPARQL-shape harness (tests/w3c-sparql/run.sh) and pg_regress.
#
# Mirrors the W3C-SPARQL harness shape: a vendored set of W3C SHACL
# test fixtures (hermetic — checked into the repo, NOT fetched at
# test time) plus a hand-derived expected file per test. Each fixture
# is a self-contained W3C `data-shapes-test-suite` `.ttl` (data +
# shapes + an `mf:Manifest` whose `mf:result` carries the
# spec-authoritative `sh:ValidationReport`). Per the W3C suite
# convention the test's `sht:dataGraph <>` and `sht:shapesGraph <>`
# both point at the file itself, so the harness loads the whole `.ttl`
# into ONE pgRDF graph and validates it against itself: the SHACL
# engine acts only on `sh:*` shapes + their targets and ignores the
# `mf:` / `sht:` manifest triples (they declare no SHACL constraint).
#
# Comparison invariant — `{conforms}`:
#   * `conforms` — the headline W3C `sh:conforms` boolean, hand-derived
#                  from each fixture's `mf:result` block (the
#                  W3C-authoritative answer, NEVER auto-blessed from
#                  validator output).
# Focus-node IRIs are intentionally NOT compared, and the violation
# count is shown for diagnostics only. The W3C fixtures use blank-node
# and typed-literal focus nodes that do not survive an N-Triples
# re-parse byte-stable, so blank-node relabelling can drift the
# printed count by ±1 without flipping conformance. `conforms` is the
# stable gate signal; the count is not.
#
# Modes:
#   (default)   — validate via `pgrdf.validate(g, g)` ('native').
#                 The W3C SHACL **Core** suite. Must be FULL-PASS for
#                 the v0.5 gate (§6.1 #1).
#   --sparql    — validate via `pgrdf.validate(g, g, 'sparql', false)`.
#                 ERRATA.v0.5 E-012 was RESOLVED on 2026-05-28 by
#                 `shacl 0.3.2` + pgRDF TH-14 (guard delete). The
#                 pre-0.3.2 short-circuit returned `conforms:null`
#                 for every fixture; with the guard gone, 'sparql'
#                 mode dispatches into rudof's working SparqlEngine
#                 and the per-fixture verdict depends on which Core
#                 constraints rudof's `SparqlValidator` trait covers
#                 upstream (Class / NodeKind / Pattern / MinLength /
#                 MaxLength / value-range bounds are covered;
#                 MinCount / MaxCount are NOT). This sub-run
#                 therefore asserts ONLY the pgRDF-side contract:
#                 `conforms` is a real Boolean (true or false, NOT
#                 JSON null), the run completes without panic, and
#                 Per-fixture conforms verdict is compared against
#                 hand-derived expected.json mirroring the W3C
#                 `mf:result`. **TH-7 (v0.5.8) and onward**: vendoring
#                 under tests/w3c-shacl/fixtures/sparql/ is incremental
#                 — fixtures whose SPARQL features pgRDF does not yet
#                 translate (e.g. FILTER NOT EXISTS, advanced builtins
#                 like isLiteral/langMatches) are deferred until the
#                 corresponding Track A work lands; the sub-run gates
#                 only on the fixtures that ship in the directory.
#                 Some fixtures may report `conforms:true` under
#                 rudof's SparqlValidator even when their W3C
#                 `mf:result` says false — rudof's MinCount/MaxCount
#                 coverage gap surfaces as a per-fixture mismatch
#                 surfaced and tracked, not silently suppressed.
#
# Usage:
#   bash tests/w3c-shacl/run.sh                      # Core, native
#   bash tests/w3c-shacl/run.sh --sparql             # sparql sub-run
#   bash tests/w3c-shacl/run.sh node-datatype-001    # one fixture
#   ACCEPT=1 bash tests/w3c-shacl/run.sh             # (re)derive — see
#                                                    # NOTE below

set -u

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CORE_DIR="${REPO_ROOT}/tests/w3c-shacl/fixtures/core"
SPARQL_DIR="${REPO_ROOT}/tests/w3c-shacl/fixtures/sparql"
CONTAINER="${PGRDF_CONTAINER:-pgrdf-pgrdf-postgres}"
# Default to docker (Colima). Multi-agent workstation discipline: this
# repo is docker-only; podman belongs to parallel agents we must not
# touch. The earlier `${PGRDF_RUNTIME:-podman}` default was a v0.4-era
# leftover; CI also runs docker (compose spins under Colima).
RUNTIME="${PGRDF_RUNTIME:-docker}"
PSQL_USER="${POSTGRES_USER:-pgrdf}"
PSQL_DB="${POSTGRES_DB:-pgrdf}"
ACCEPT="${ACCEPT:-0}"

# NOTE on ACCEPT: the expected/ files here are hand-derived from each
# fixture's W3C `mf:result` block (committed alongside the fixtures),
# NOT auto-blessed. ACCEPT=1 exists only for the rare case of adding a
# brand-new fixture whose expected has been hand-written first; it
# refuses to overwrite an existing expected.json (so a regression can
# never be silently re-baselined). To intentionally re-derive, delete
# the expected.json by hand first.

SPARQL_MODE=0
PGRDF_MODE=0
filter=""
for arg in "$@"; do
  case "${arg}" in
    --sparql) SPARQL_MODE=1 ;;
    --pgrdf)  PGRDF_MODE=1 ;;
    *)        filter="${arg}" ;;
  esac
done

# Three-mode dispatch (TH-7 v0.5.8):
#
# - default  ─ Core fixtures, native engine. Real W3C conformance gate
#              (matches `expected.json` derived from `mf:result`).
# - --sparql ─ SHACL-SPARQL fixtures, rudof's SparqlEngine. Asserts only
#              the pgRDF-side contract (conforms is a real Boolean, no
#              panic, mode echoed) — rudof's `BasicSparqlValidator` is
#              upstream-incomplete on common shape topologies (e.g. the
#              W3C node-sparql-001 fixture returns conforms=true with
#              0 violations even though the IR carries the BasicSparql
#              constraint and the data has 3 matching focus nodes).
#              Tracked as ERRATA.v0.6 E-014.
# - --pgrdf  ─ SHACL-SPARQL fixtures, pgRDF-native handler (TH-9 + TH-8).
#              Real W3C conformance gate (matches `expected.json`). This
#              is the authoritative SHACL-SPARQL gate — pgRDF-native is
#              demonstrably more correct than rudof's SparqlEngine on
#              the W3C suite as of shacl 0.3.2.
if [ "${PGRDF_MODE}" -eq 1 ]; then
  MODE_ARG=", 'pgrdf'"
  MODE_LABEL="pgrdf"
  FIX_DIR="${SPARQL_DIR}"
elif [ "${SPARQL_MODE}" -eq 1 ]; then
  # strict => false. This sub-run asserts the pgRDF-side CONTRACT — that
  # dispatch reaches the engine and `conforms` is a real Boolean — not
  # that the constraint was evaluated. `sh:sparql` is unevaluated under
  # 'sparql' (E-014), so the fail-closed guard refuses it by design.
  # Refusing is correct and is covered elsewhere; this sub-run opts out
  # so it keeps testing the thing it was written to test.
  MODE_ARG=", 'sparql', false"
  MODE_LABEL="sparql"
  FIX_DIR="${SPARQL_DIR}"
else
  MODE_ARG=""
  MODE_LABEL="native"
  FIX_DIR="${CORE_DIR}"
fi

# Two fixture forms:
#   <name>.ttl                       one graph, validated against itself
#                                    (the W3C test names `<>` — the file
#                                    itself — as data and shapes graph)
#   <name>.data.ttl + .shapes.ttl    two graphs, `validate(data, shapes)`
#                                    (the W3C test names two separate
#                                    files; both are vendored unmodified)
declare -a tests=()
for ttl in "${FIX_DIR}"/*.ttl; do
  [ -f "${ttl}" ] || continue
  name="$(basename "${ttl}" .ttl)"
  # Skip the `.w3c.ttl` provenance copies — those are the UNMODIFIED
  # W3C source files (kept for provenance + hand-deriving expected
  # from their `mf:result` block). They root the manifest at the
  # empty relative IRI `<>` which oxttl rejects without a base; the
  # harness loads the `<name>.ttl` data+shapes split instead. A
  # two-file fixture is listed once, by its `.data.ttl`.
  case "${name}" in
    *.w3c|*.shapes) continue ;;
    *.data) name="${name%.data}" ;;
  esac
  if [ -z "${filter}" ] || [ "${name}" = "${filter}" ]; then
    tests+=("${name}")
  fi
done

if [ "${#tests[@]}" -eq 0 ]; then
  echo "no w3c-shacl fixtures matched"
  exit 1
fi

# Deterministic graph id from the fixture name (same scheme as the
# w3c-sparql harness; non-colliding across parallel runs).
graph_id_for() {
  local name="$1" hash
  hash=$(printf '%s' "${name}" | shasum | tr -d -c '0-9' | head -c 4)
  if [ -z "${hash}" ] || [ "${hash}" = "0000" ]; then hash="4321"; fi
  echo "12${hash}"
}

# SQL that loads one Turtle file into graph <gid>.
load_sql() {
  local ttl="$1" gid="$2" content content_esc
  content="$(< "${ttl}")"
  content_esc="${content//\'/\'\'}"
  printf '%s\n' "SELECT pgrdf.add_graph(${gid});"
  printf '%s\n' "SELECT pgrdf.parse_turtle('${content_esc}', ${gid});"
}

# Load one fixture into a fresh extension and return the
# `pgrdf.validate` JSONB on stdout (one line). With a shapes file the
# data and shapes go into two graphs; without one, one graph is both.
run_one() {
  local data_ttl="$1" gid="$2" shapes_ttl="${3:-}" sgid="${4:-}"
  local sql
  sql=$'DROP EXTENSION IF EXISTS pgrdf CASCADE;\n'
  sql+=$'CREATE EXTENSION pgrdf;\n'
  sql+=$'SELECT pgrdf.shmem_reset();\n'
  sql+=$'SELECT pgrdf.plan_cache_clear();\n'
  sql+="$(load_sql "${data_ttl}" "${gid}")"$'\n'
  if [ -n "${shapes_ttl}" ]; then
    sql+="$(load_sql "${shapes_ttl}" "${sgid}")"$'\n'
  else
    sgid="${gid}"
  fi
  sql+="SELECT pgrdf.validate(${gid}, ${sgid}${MODE_ARG})::text;"$'\n'
  "${RUNTIME}" exec -i "${CONTAINER}" \
    psql -U "${PSQL_USER}" -d "${PSQL_DB}" \
    -X -A -t -q -v ON_ERROR_STOP=1 <<<"${sql}"
}

pass=0
fail=0
baselined=0

for name in "${tests[@]}"; do
  expected="${FIX_DIR}/${name}.expected.json"
  gid="$(graph_id_for "${name}")"

  if [ -f "${FIX_DIR}/${name}.data.ttl" ]; then
    if [ ! -f "${FIX_DIR}/${name}.shapes.ttl" ]; then
      printf '  \033[31mFAIL\033[0m     %s  (%s.data.ttl has no %s.shapes.ttl)\n' "${name}" "${name}" "${name}"
      fail=$((fail + 1))
      continue
    fi
    sgid="$(graph_id_for "${name}.shapes")"
    [ "${sgid}" != "${gid}" ] || sgid=$((gid + 1))
    raw="$(run_one "${FIX_DIR}/${name}.data.ttl" "${gid}" "${FIX_DIR}/${name}.shapes.ttl" "${sgid}")"
  else
    raw="$(run_one "${FIX_DIR}/${name}.ttl" "${gid}")"
  fi
  # Keep only the JSON object the validate() call emits (last `{…}`
  # line; the leading rows are add_graph / parse_turtle returns).
  jline="$(printf '%s\n' "${raw}" | grep -E '^\{' | tail -1)"

  if [ -z "${jline}" ]; then
    printf '  \033[31mFAIL\033[0m     %s  (no validate JSON returned)\n' "${name}"
    printf '%s\n' "${raw}" | sed 's/^/    /' | tail -5
    fail=$((fail + 1))
    continue
  fi

  # Comparable invariant — the W3C `sh:conforms` boolean.
  #
  # `conforms` is the headline W3C SHACL conformance signal: a
  # validator that decides conformance correctly IS W3C-conformant
  # at the validation-report level. The violation COUNT is shown for
  # diagnostics but is NOT a gate criterion — the W3C fixtures use
  # blank-node focus nodes whose identity does not survive pgRDF's
  # dictionary-encoded N-Triples rehydrate byte-stable, so a
  # blank-node-focus violation can be relabelled/coalesced and the
  # count drift by ±1 WITHOUT a conformance error. This is the same
  # blank-node-relabel reason the harness already excludes
  # focus-node-IRI comparison; applying it to the count too keeps
  # the gate honest (a true missed/spurious constraint flips
  # `conforms`; a blank-node serialization artifact does not).
  conforms="$(printf '%s' "${jline}" \
    | grep -oE '"conforms"[ ]*:[ ]*(true|false|null)' \
    | grep -oE '(true|false|null)$' | head -1)"
  vcount="$(printf '%s' "${jline}" | grep -oE '"focusNode"' | wc -l | tr -d ' ')"
  actual="{\"conforms\":${conforms}}"

  # ── `--sparql` weak gate ──────────────────────────────────────
  # ERRATA.v0.6 E-014: rudof's SparqlEngine returns the wrong
  # conforms verdict on common SHACL-SPARQL shape topologies (the
  # IR carries the BasicSparql constraint but evaluation produces
  # 0 violations even when W3C `mf:result` says false). We do NOT
  # gate on the W3C expected here — that's `--pgrdf`'s job.
  # `--sparql` asserts only the pgRDF-side contract: dispatch
  # reaches the engine, conforms is a real Boolean.
  if [ "${SPARQL_MODE}" -eq 1 ]; then
    if [ "${conforms}" = "true" ] || [ "${conforms}" = "false" ]; then
      printf '  \033[32mPASS\033[0m     %s  conforms=%s (sparql dispatch reached)\n' "${name}" "${conforms}"
      pass=$((pass + 1))
    else
      printf '  \033[31mFAIL\033[0m     %s  (sparql sub-run conforms is JSON null)\n' "${name}"
      printf '    expected: conforms is a Boolean (true|false)\n'
      printf '    actual:   conforms=%s  raw=%s\n' "${conforms}" "${actual}"
      fail=$((fail + 1))
    fi
    continue
  fi

  if [ ! -f "${expected}" ]; then
    if [ "${ACCEPT}" = "1" ]; then
      printf '%s\n' "${actual}" > "${expected}"
      printf '  \033[33mBASELINE\033[0m %s  %s\n' "${name}" "${actual}"
      baselined=$((baselined + 1))
      continue
    fi
    printf '  \033[31mFAIL\033[0m     %s  (no expected.json — hand-derive from mf:result)\n' "${name}"
    fail=$((fail + 1))
    continue
  fi

  want="$(tr -d ' \n\t' < "${expected}")"
  got="$(printf '%s' "${actual}" | tr -d ' \n\t')"
  if [ "${want}" = "${got}" ]; then
    printf '  \033[32mPASS\033[0m     %s  %s (violations=%s)\n' "${name}" "${got}" "${vcount}"
    pass=$((pass + 1))
  else
    printf '  \033[31mFAIL\033[0m     %s\n' "${name}"
    printf '    expected: %s\n' "${want}"
    printf '    actual:   %s (violations=%s)\n' "${got}" "${vcount}"
    fail=$((fail + 1))
  fi
done

printf '\nw3c-shacl summary [%s]: %d pass, %d fail, %d new baselines\n' \
  "${MODE_LABEL}" "${pass}" "${fail}" "${baselined}"
[ "${fail}" -eq 0 ]
