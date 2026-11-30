# syntax=docker/dockerfile:1.4@sha256:9ba7531bd80fb0a858632727cf7a112fbfd19b17e94c4e84ced81e24ef1a0dbc
#
# Linux builder for pgRDF — produces glibc-trixie artifacts that the
# postgres:18-trixie container can load directly via bind mount.
#
# The build container's userland (Debian trixie) — NOT the host runner
# OS — determines the .so's glibc floor. Building both arches inside
# this same trixie image is what gives the amd64 and arm64 leaves a
# CONSISTENT floor from the SAME commit (issue #67): a bare-runner
# build floored each arch at whatever the runner shipped (an accident
# of runner selection), which shipped a 2.39-floored arm64 .so that
# would not load on the downstream base. See PROVENANCE.md Rule 9.
#
# This Containerfile uses BuildKit cache mounts (the `# syntax=` line
# at the top + `--mount=type=cache` on RUN steps). Cargo's registry,
# git checkout cache, and the project's target/ directory all live in
# build-scoped cache volumes that persist across builds without
# accumulating in image layers. Net effect: rebuilding after a source
# change produces a ~200 MB "dangling" intermediate image instead of
# the ~5.7 GB we used to leave behind every time.
#
# Requires BuildKit. The Justfile sets DOCKER_BUILDKIT=1 already; for
# manual builds use `DOCKER_BUILDKIT=1 docker build ...`.
#
# Run via `just build-ext` (preferred) or:
#   DOCKER_BUILDKIT=1 docker build -t pgrdf-builder -f compose/builder.Containerfile .
#   docker run --rm -v "$PWD/compose/extensions:/out" pgrdf-builder
#
# Every image this file pulls is pinned by digest: the BuildKit
# front end (`# syntax=` above) and both stage bases below. A tag on
# Docker Hub can be moved; a digest names exactly the bytes the
# release is built from. The tag stays in front of the digest for
# readers; docker resolves the digest and ignores the tag. The pins
# are multi-arch index digests, so amd64 and arm64 builds each get
# their own platform image. release.yml reads the builder pin from
# the `AS builder` line below into the release MANIFEST.json.
#
# To move a pin: resolve the tag's index digest, e.g.
#   docker buildx imagetools inspect docker.io/library/rust:<tag>
# and replace the digest. Packages that apt installs on top of the base
# (the PostgreSQL headers from apt.postgresql.org) are still the current
# ones at build time; the digest pins the base, not the apt layer.

FROM docker.io/library/rust:1.99.1-trixie@sha256:8a4e90c7946b74626488b1446f712c0fe0ed1a596cbd3d871684bc9c5433ae07 AS builder

ARG PG_MAJOR=18
ARG PGRX_VERSION=0.20.1
# Build identity baked into the .so via option_env!("PGRDF_BUILD_ID") —
# pgrdf.build_id() reports this. CI passes the tag; a build without it
# honestly reports "unknown" (#112). No paths/host/user, readable by any role.
ARG PGRDF_BUILD_ID=unknown
ENV PGRDF_BUILD_ID=${PGRDF_BUILD_ID}

# Postgres dev headers + full server (initdb for pgrx tests) + sudo
# for the pgrx-tests RUNAS path. apt cache lives in a BuildKit cache
# mount so repeated builds don't redo the index update + downloads.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    rm -f /etc/apt/apt.conf.d/docker-clean && \
    apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl gnupg lsb-release \
        build-essential pkg-config libssl-dev libclang-dev \
    && curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
        | gpg --dearmor -o /usr/share/keyrings/postgresql-archive-keyring.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/postgresql-archive-keyring.gpg] http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
        > /etc/apt/sources.list.d/pgdg.list \
    && apt-get update && apt-get install -y --no-install-recommends \
        postgresql-server-dev-${PG_MAJOR} \
        postgresql-${PG_MAJOR} \
        sudo \
    && echo 'postgres ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/postgres-nopasswd

ENV PGRX_HOME=/opt/pgrx

# cargo-pgrx install + pgrx init. Both use the cargo cache mounts so
# the downloaded crate sources and built dep state stay out of the
# image layer.
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    cargo install cargo-pgrx --locked --version "=${PGRX_VERSION}"

RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    cargo pgrx init --pg${PG_MAJOR} "$(which pg_config)" \
    && chown -R postgres:postgres /opt/pgrx

WORKDIR /work
COPY . .

# Package the extension. target/ is a cache mount so the multi-GB
# cargo dep build state lives in a build-scoped cache volume, not
# the image layer. The artifacts we actually need land in /artifacts
# which is a tiny dir in the image (~700 KB).
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    --mount=type=cache,target=/work/target,sharing=locked \
    cargo pgrx package --pg-config "$(which pg_config)" \
    && mkdir -p /artifacts/lib /artifacts/share/extension \
    && cp /work/target/release/pgrdf-pg${PG_MAJOR}/usr/lib/postgresql/${PG_MAJOR}/lib/pgrdf.so \
          /artifacts/lib/pgrdf.so \
    && cp /work/target/release/pgrdf-pg${PG_MAJOR}/usr/share/postgresql/${PG_MAJOR}/extension/pgrdf.control \
          /artifacts/share/extension/ \
    && cp /work/target/release/pgrdf-pg${PG_MAJOR}/usr/share/postgresql/${PG_MAJOR}/extension/*.sql \
          /artifacts/share/extension/

# Stage 2: minimal export image. `podman run` copies /out into the
# host (compose/extensions/).
FROM docker.io/library/debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS export
COPY --from=builder /artifacts/lib/pgrdf.so /out/lib/pgrdf.so
COPY --from=builder /artifacts/share/extension/ /out/share/extension/
CMD ["sh", "-c", "cp -r /out/* /export/ && ls -laR /export"]
