set shell := ["bash", "-uc"]

PG_MAJOR := env_var_or_default("PG_MAJOR", "18")

# Two container runtimes, scoped by purpose:
#   BUILD = docker (Colima)  — heavy builder images (~5 GB) + cargo cache live
#                              in the Colima VM (100 GB) rather than the
#                              podman VM (30 GB, used for the user's other
#                              container setups).
#   RUN   = podman           — boots the compose stack (postgres:18 + the
#                              extension files bind-mounted from the host).
# Override either via env: `PGRDF_BUILD_RUNTIME=podman just build-ext` etc.
BUILD := env_var_or_default("PGRDF_BUILD_RUNTIME", "docker")
RUN   := env_var_or_default("PGRDF_RUN_RUNTIME",   "podman")
PGXN_DIST_DIR := env_var_or_default("PGRDF_PGXN_DIST_DIR", "dist/pgxn")

# Linux build cache lives in a docker named volume inside Colima
# (which has 100 GB). A bind-mount to the macOS host was the cleaner
# idea, but Postgres's data-directory ownership check trips on Colima's
# rootless user-namespace mapping (host UID 501 ↔ container root,
# container postgres UID 100 has no host-side counterpart). The named
# volume side-steps that without using the podman VM's disk.
TARGET_VOLUME := "pgrdf-target-pg" + PG_MAJOR

# List recipes.
default:
    @just --list

# Print which runtime each recipe uses (sanity check).
runtimes:
    @echo "BUILD = {{BUILD}} ({{ if BUILD == 'docker' { 'Colima target' } else { 'native podman' } }})"
    @echo "RUN   = {{RUN}}"
    @echo "TARGET_VOLUME = {{TARGET_VOLUME}}"

# Initialize pgrx state on the macOS host (one-time, for `just dev`).
pgrx-init:
    cargo pgrx init --pg{{PG_MAJOR}} download

# Fast dev loop: pgrx-managed Postgres on the host (native build).
# Currently blocked on a darwin link-flag issue; tracked in ERRATA.
dev:
    cargo pgrx run pg{{PG_MAJOR}}

# Format + lint (host).
fmt:
    cargo fmt --all
clippy:
    cargo clippy --no-default-features --features pg{{PG_MAJOR}} -- -D warnings

# Native pgrx integration tests on the host (same caveat as `just dev`).
test-native:
    cargo pgrx test pg{{PG_MAJOR}}

# pgrx integration tests inside the linux builder container.
# Runs in Colima (BUILD={{BUILD}}) so the heavy cargo cache lives in Colima's
# VM, not the podman one. Source is bind-mounted from the host; the Linux
# build cache lands at $PWD/.target-linux/pg{{PG_MAJOR}} on the host so
# disk pressure is on macOS (lots of space), not the VM.
test:
    {{BUILD}} volume create {{TARGET_VOLUME}} >/dev/null 2>&1 || true
    {{BUILD}} run --rm \
        -v "$PWD:/work" \
        -v {{TARGET_VOLUME}}:/work/target \
        --workdir /work \
        -e CARGO_PGRX_TEST_RUNAS=postgres \
        pgrdf-builder-rust:pg{{PG_MAJOR}} \
        bash -c 'rm -rf /work/target/test-pgdata && chown -R postgres:postgres /work/target && cargo pgrx test --no-default-features --features pg{{PG_MAJOR}} pg{{PG_MAJOR}}'

# pg_regress-style golden tests piped at the compose Postgres on podman.
# Set ACCEPT=1 to re-baseline expected/.
test-regression:
    PGRDF_RUNTIME={{RUN}} bash tests/regression/run.sh

test-regression-accept:
    ACCEPT=1 PGRDF_RUNTIME={{RUN}} bash tests/regression/run.sh

# W3C-shape SPARQL harness against the compose Postgres on podman.
# Each subdir of tests/w3c-sparql/ is one test (data.ttl + query.rq + expected.jsonl).
test-w3c:
    PGRDF_RUNTIME={{RUN}} bash tests/w3c-sparql/run.sh

# W3C SHACL conformance harness against the compose Postgres on
# podman (v0.5-FUTURE §6). All 98 W3C SHACL Core tests, vendored, each
# graded on its W3C sh:conforms verdict ({conforms} in expected.json).
# `--pgrdf` grades the SHACL-SPARQL fixtures through pgRDF's own
# sh:sparql handler; `--sparql` runs them through the upstream engine
# and checks only that conforms is a Boolean (ERRATA.v0.6 E-014).
# Details: tests/w3c-shacl/README.md.
test-shacl-manifest *ARGS:
    PGRDF_RUNTIME={{RUN}} bash tests/w3c-shacl/run.sh {{ARGS}}

# LUBM-shape correctness gate against the compose Postgres on podman.
# Same pattern as test-w3c; deferred LUBM-1/10/100 + cross-engine bench
# tracked in tests/perf/README.md.
test-lubm:
    PGRDF_RUNTIME={{RUN}} bash tests/perf/lubm-shape/run.sh

# TF-12 LUBM test bed (containerised UBA generator). Docker-only via
# Colima; never runs Java on the host. Output written to the docker
# named volume `pgrdf-lubm-data`; image name `pgrdf-lubm-generator`.
#
# Build the generator image (one-time, ~270 MB; subsequent builds
# hit the cargo / apt layer cache).
lubm-build:
    docker build -t pgrdf-lubm-generator:latest tests/perf/lubm/generator/

# Generate LUBM-N (default N=10) into the docker named volume
# `pgrdf-lubm-data`. The volume is created on first run; subsequent
# runs overwrite the `lubm-<N>/` subdir. Data is discardable
# (`docker volume rm pgrdf-lubm-data` to free).
lubm-gen UNIV_COUNT="10":
    docker volume inspect pgrdf-lubm-data >/dev/null 2>&1 || docker volume create pgrdf-lubm-data
    docker run --rm \
        -v pgrdf-lubm-data:/data \
        pgrdf-lubm-generator:latest \
        {{UNIV_COUNT}}

# Free the LUBM data volume. Idempotent; safe to re-run.
lubm-clean:
    -docker volume rm pgrdf-lubm-data

# TF-7 — LUBM-10 dev-gate. Runs the TF-10 perf runner against the
# `pgrdf-lubm-data` docker volume (`just lubm-build` + `just lubm-gen 10`
# must have populated it), then compare-to-baseline.py fails the recipe
# if any fixture's correctness fields drift OR if elapsed_ms is outside
# the per-fixture comparison_tolerance.elapsed_ms_pct. Fast-failing on
# regression is the contract here — output goes to
# target/perf-report.json (gitignored under target/).
test-lubm-10:
    mkdir -p target
    OUTFILE=target/perf-report.json \
    JSON_SCHEMA_VALIDATE=0 \
        bash tests/perf/lubm/run-lubm.sh 10
    python3 tests/perf/lubm/compare-to-baseline.py \
        --actual target/perf-report.json \
        --baseline tests/perf/lubm/baseline.lubm-10.json

# LUBM-1 dev-iteration recipe (TA-12). Smaller, faster-iterating
# baseline for Track A's ingest-path spikes (TA-11 heap_multi_insert,
# TA-10 CopyBinary, TA-9 decision). ~1.5s end-to-end vs LUBM-10's
# ~22s; useful for prototyping where the cycle time matters.
test-lubm-1:
    mkdir -p target
    OUTFILE=target/perf-report.json \
    JSON_SCHEMA_VALIDATE=0 \
        bash tests/perf/lubm/run-lubm.sh 1
    python3 tests/perf/lubm/compare-to-baseline.py \
        --actual target/perf-report.json \
        --baseline tests/perf/lubm/baseline.lubm-1.json

# Benchmark harness — runs LUBM-N ingest + RDFS + OWL-RL materialize
# + Q14, appends per-run JSON to `target/perf-history/runs.jsonl`,
# and re-renders the HTML report. The history dir is gitignored;
# accumulates locally so you can see drift run-to-run. CI uploads
# the dir as an artifact (perf-nightly.yml). Default LUBM-10.
benchmark LUBM_N="10":
    mkdir -p target
    bash tests/perf/benchmark-runner.sh {{LUBM_N}}
    @echo
    @echo "Open target/perf-history/index.html in a browser to see the report."

# Just re-render the HTML report from existing runs.jsonl (no new
# benchmark run). Useful after editing render-history.py.
benchmark-report:
    python3 tests/perf/render-history.py \
        --history target/perf-history/runs.jsonl \
        --out     target/perf-history/index.html

# pg_dump / pg_restore round trip (#152): the registry, every triple, the
# dictionary, lock state and both id allocators survive, and the restored
# database keeps working. Needs a superuser connection: set
# PGRDF_UPGRADE_PSQL to the psql command (default `psql -X`). The gate
# creates and drops its own two databases and touches nothing else.
test-pg-dump-roundtrip:
    bash tests/upgrade/dump-roundtrip.sh

# Prove that compose/extensions/ matches a fresh build from this source tree
# and that the running container has those exact bytes mounted.
test-artifact-parity:
    PGRDF_RUNTIME={{RUN}} PGRDF_BUILD_RUNTIME={{BUILD}} bash tests/regression/scripts/verify-installed-artifacts.sh

# Full local test bar: container-based pgrx tests + compose regression.
# Kept narrow for back-compat; `just test-everything` is the broader sweep.
test-all: test test-regression

# Every test layer that runs against the live compose Postgres
# (no pgrx framework needed — the compose runtime is the only dep).
test-conformance: test-regression test-w3c test-shacl-manifest test-lubm test-pg-dump-roundtrip

# Every test layer end-to-end: pgrx integration + every compose-based harness.
test-everything: test test-conformance

# Build the extension package locally (target/release/pgrdf-pgN/).
package:
    cargo pgrx package --pg-config "$(cargo pgrx info pg-config pg{{PG_MAJOR}})"

# Build a PGXN-ready source archive locally and place it under an ignored dir.
pgxn-dist:
    #!/usr/bin/env bash
    set -euo pipefail
    ver="$(sed -n "s/^default_version = '\\(.*\\)'/\\1/p" pgrdf.control)"
    outdir="{{PGXN_DIST_DIR}}"
    out="${outdir}/pgrdf-${ver}.zip"
    mkdir -p "${outdir}"
    make dist
    mv "pgrdf-${ver}.zip" "${out}"
    printf '%s\n' "${out}"

# Build extension inside the linux builder container; export artifacts to
# compose/extensions/ on the host. The compose stack (podman) bind-mounts
# them from there.
#
# Tags BOTH multi-stage targets:
#   - pgrdf-builder-rust:pgN (fat, ~5 GB, source of cargo + pgrx + postgres-N)
#   - pgrdf-builder:pgN      (slim, ~100 MB, holds /out artifacts)
build-ext:
    # DOCKER_BUILDKIT=1 enables the # syntax= and --mount=type=cache
    # directives in compose/builder.Containerfile. Without it the
    # build silently falls back to the legacy builder and the
    # cache-mounts are ignored — image layers bloat right back.
    # PGRDF_BUILD_ID: same seam CI uses (release.yml passes the tag) — a
    # local build names itself via git describe, `-dirty` included, so a
    # workstation .so never reports "unknown" and never impersonates CI.
    DOCKER_BUILDKIT=1 {{BUILD}} build --target builder \
        -t pgrdf-builder-rust:pg{{PG_MAJOR}} \
        --build-arg PG_MAJOR={{PG_MAJOR}} \
        --build-arg PGRDF_BUILD_ID="$(git describe --tags --match 'v*' --always --dirty)" \
        -f compose/builder.Containerfile .
    DOCKER_BUILDKIT=1 {{BUILD}} build \
        -t pgrdf-builder:pg{{PG_MAJOR}} \
        --build-arg PG_MAJOR={{PG_MAJOR}} \
        --build-arg PGRDF_BUILD_ID="$(git describe --tags --match 'v*' --always --dirty)" \
        -f compose/builder.Containerfile .
    rm -rf compose/extensions/lib compose/extensions/share
    mkdir -p compose/extensions/lib compose/extensions/share/extension
    {{BUILD}} run --rm \
        -v "$PWD/compose/extensions:/export" \
        pgrdf-builder:pg{{PG_MAJOR}}

# Boot the compose stack on podman.
compose-up:
    cd compose && {{RUN}} compose up -d
compose-down:
    cd compose && {{RUN}} compose down
compose-logs:
    cd compose && {{RUN}} compose logs -f postgres

# psql shell against the compose Postgres.
psql:
    cd compose && {{RUN}} compose exec postgres psql -U pgrdf -d pgrdf

# End-to-end smoke: build (Colima), boot (podman), create extension, version.
smoke: build-ext compose-up
    sleep 5
    cd compose && {{RUN}} compose exec postgres psql -U pgrdf -d pgrdf -c "CREATE EXTENSION IF NOT EXISTS pgrdf;"
    cd compose && {{RUN}} compose exec postgres psql -U pgrdf -d pgrdf -c "SELECT pgrdf.version();"

# Fresh-compose smoke — wipe compose, rebuild the extension, boot from
# scratch, then run every compose-based test harness (regression +
# W3C-shape + LUBM-shape). Use this after touching anything in compose/,
# fixtures/, or the test SQL fixtures themselves.
smoke-cold: compose-down build-ext compose-up
    sleep 5
    cd compose && {{RUN}} compose exec postgres psql -U pgrdf -d pgrdf -c "CREATE EXTENSION IF NOT EXISTS pgrdf;"
    just test-artifact-parity
    just test-conformance
