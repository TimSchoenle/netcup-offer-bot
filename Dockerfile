# syntax=docker/dockerfile:1.29@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# Global Build Args
ARG BINARY_NAME=netcup-offer-bot
ARG USER_ID=1001
ARG GROUP_ID=1001
ARG EXECUTION_DIRECTORY=/app

FROM lukemathwalker/cargo-chef:latest-rust-alpine@sha256:3dc65f92f830cadaa78d29ddcc8e23a22c5d6785f7758afdf50eba4e88238966 AS chef-base
ARG EXECUTION_DIRECTORY

RUN apk add --no-cache \
    musl-dev \
    openssl-dev \
    openssl-libs-static \
    pkgconfig \
    upx

WORKDIR ${EXECUTION_DIRECTORY}

# The compiler `rust-toolchain.toml` pins, installed before any stage forks. Without it the
# toolchain would be whichever release the base image happens to carry, and only the stages that
# `COPY . .` would see the pin: `cargo chef cook` and `cargo build` would then compile with
# different rustc releases, and the build would recompile every dependency the cook just cached.
# Copied on its own so that no other change to the tree invalidates this layer.
COPY rust-toolchain.toml ./
RUN rustup toolchain install --no-self-update

# Per-architecture build parameters.
#
# Resolving them through stage names rather than a shell case makes an unsupported
# TARGETARCH fail the build immediately ("stage not found") instead of silently
# producing an artifact for the wrong target.
#
# The image is built natively on a runner of the matching architecture, so
# BUILD_TARGET is always the host triple and no cross toolchain is required.
#
# UPX_ENABLED is off on arm64: the UPX stub assumes a 4 KiB kernel page size, so
# packed arm64 binaries fail to start on 64 KiB-page kernels (RHEL/CentOS arm64
# and similar). The few megabytes saved are not worth an image that cannot run.
FROM chef-base AS chef-amd64
ENV BUILD_TARGET=x86_64-unknown-linux-musl \
    UPX_ENABLED=1

FROM chef-base AS chef-arm64
ENV BUILD_TARGET=aarch64-unknown-linux-musl \
    UPX_ENABLED=0

FROM chef-${TARGETARCH} AS chef

FROM chef AS planner
COPY . .
RUN cargo chef prepare --recipe-path recipe.json

FROM chef AS builder

ARG EXECUTION_DIRECTORY
ARG BINARY_NAME
ARG TARGETARCH

COPY --from=planner /app/recipe.json recipe.json

# Cache mounts are scoped per architecture so that multi-platform builds sharing a
# single builder cannot overwrite each other's artifacts.
RUN --mount=type=cache,target=/usr/local/cargo/registry,id=cargo-registry-${TARGETARCH} \
    --mount=type=cache,target=/usr/local/cargo/git,id=cargo-git-${TARGETARCH} \
    cargo chef cook --release --target ${BUILD_TARGET} --recipe-path recipe.json

COPY . .

# Builds on the dependencies the cook step left in `target/`, so only this crate compiles here.
# `target/` must not be a cache mount: a mount hides what the cook layer put there, and in CI,
# where cache mounts start empty, every dependency was compiled a second time.
#
# `target/` is removed in the same step, so this layer holds the binary and nothing else. It
# changes with every commit, and it is what the layer cache would otherwise export on every run.
RUN --mount=type=cache,target=/usr/local/cargo/registry,id=cargo-registry-${TARGETARCH} \
    --mount=type=cache,target=/usr/local/cargo/git,id=cargo-git-${TARGETARCH} \
    cargo build --release --target ${BUILD_TARGET} && \
    cp ${EXECUTION_DIRECTORY}/target/${BUILD_TARGET}/release/${BINARY_NAME} /tmp/${BINARY_NAME} && \
    rm -rf ${EXECUTION_DIRECTORY}/target

# Upload debug symbols to Sentry before stripping.
#
# Runs in Sentry's own image, pinned by digest, which Renovate bumps like the base images. The CLI
# is not copied out of it: since v4 the binary is linked against glibc and cannot start on Alpine.
# The index is multi-platform, so BuildKit picks the image for the architecture being built.
FROM getsentry/sentry-cli:4.9.0@sha256:515b091acc4582709f6aefe649223b7fa9236e38a0999640adf543d9d22b53f0 AS symbols

ARG EXECUTION_DIRECTORY
ARG BINARY_NAME

# The upload below runs only when a token is supplied, which CI never does. Without this, a CLI
# that cannot start on the build architecture would surface only in the release job.
RUN sentry --version

# `--include-sources` reads the sources at the paths the debug info names, so the tree has to sit
# where `builder` compiled it.
COPY . ${EXECUTION_DIRECTORY}
COPY --from=builder /tmp/${BINARY_NAME} /tmp/${BINARY_NAME}

ARG TARGETARCH
ARG SENTRY_ORG
ARG SENTRY_PROJECT

# The token reaches the CLI through SENTRY_AUTH_TOKEN; v4 has no flag for it.
RUN --mount=type=secret,id=sentry_token,env=SENTRY_AUTH_TOKEN \
    sh -eu -c '\
      if [ -n "${SENTRY_AUTH_TOKEN:-}" ] && [ -n "${SENTRY_ORG:-}" ] && [ -n "${SENTRY_PROJECT:-}" ]; then \
        echo "Uploading debug files for ${TARGETARCH} to Sentry." ; \
        sentry debug-file upload \
          --include-sources \
          "${SENTRY_ORG}/${SENTRY_PROJECT}" \
          "/tmp/${BINARY_NAME}" ; \
      else \
        echo "Skipping Sentry upload (missing token and/or org/project args)" ; \
      fi \
    '

FROM builder AS packer

ARG BINARY_NAME

# Strip and compress after uploading symbols. Nothing is read from the mount: it makes this stage
# depend on `symbols`, which BuildKit would otherwise skip, and the upload with it.
RUN --mount=type=bind,from=symbols,source=/tmp,target=/mnt/symbols \
    strip --strip-all /tmp/${BINARY_NAME} && \
    if [ "${UPX_ENABLED}" = "1" ]; then \
      upx --best --lzma /tmp/${BINARY_NAME} ; \
    else \
      echo "Skipping UPX compression for ${BUILD_TARGET}" ; \
    fi

# The configuration contract, and the labels that make it discoverable.
#
# `FROM chef` rather than `FROM builder`: the generator reads the same source tree and wants the
# same toolchain, but nothing it emits depends on the release binary having linked. Basing it on
# `builder` would queue a document that takes seconds behind a fat-LTO musl build that takes
# minutes — and would make the host-side export in CI drag that whole build along with it.
#
# Both files come out of one stage, from one source tree, in one build. That is the entire
# guarantee: the `LABEL` block in `runtime` below is checked against `contract.labels` after the
# image exists, and a document generated at some other time could disagree with it.
FROM chef AS contract-builder

ARG EXECUTION_DIRECTORY
ARG TARGETARCH
ARG VERSION

# A debug build whose only output is two text files, so debug info would be dead weight in the
# cooked layer below.
ENV CARGO_PROFILE_DEV_DEBUG=0

COPY --from=planner /app/recipe.json recipe.json

# The generator's dependencies, from the same recipe as `builder`'s, so they are cached as a layer
# that changes only with the manifests and the lockfile. The selection must match the `cargo run`
# below (profile, features, examples) or the run compiles them again.
RUN --mount=type=cache,target=/usr/local/cargo/registry,id=cargo-registry-contract-${TARGETARCH} \
    --mount=type=cache,target=/usr/local/cargo/git,id=cargo-git-contract-${TARGETARCH} \
    cargo chef cook --features config-schema --examples --recipe-path recipe.json

COPY . .

# Caches of its own, sharing none of `builder`'s. This stage depends on nothing `builder`
# produces, so BuildKit runs the two concurrently — and a BuildKit cache mount is `sharing=shared`
# by default, which put two cargo processes in one `$CARGO_HOME/git` with a `.package-cache` lock
# each. The result was `failed to clone into … no error`, non-deterministically, on whichever of
# the two lost. Separate ids remove the contention rather than serialising the two heaviest
# stages behind `sharing=locked`, and cost nothing in CI, where cache mounts are not exported and
# start empty either way.
#
# `target/` is not a cache mount, for the reason given in `builder`: the cooked dependencies live
# in the layer, and a mount would hide them. It is removed at the end so the layer holds `/out`.
#
# `--version` is passed only when the build was told a release. Absent, the document simply omits
# the field, which is what keeps the committed copy in `docs/` stable across a version bump and
# so keeps the drift gate from failing every release pull request.
RUN --mount=type=cache,target=/usr/local/cargo/registry,id=cargo-registry-contract-${TARGETARCH} \
    --mount=type=cache,target=/usr/local/cargo/git,id=cargo-git-contract-${TARGETARCH} \
    sh -eu -c '\
      mkdir -p /out ; \
      if [ -n "${VERSION:-}" ] ; then set -- --version "${VERSION}" ; else set -- ; fi ; \
      cargo run --quiet --features config-schema --example config-contract \
        -- --format contract "$@" > /out/contract.json ; \
      cargo run --quiet --features config-schema --example config-contract \
        -- --format labels   "$@" > /out/contract.labels ; \
      rm -rf target \
    '

# The two generated files and nothing else, so `--output type=local` puts them on the host
# without unpacking the builder's toolchain alongside them.
#
#   docker buildx build --target contract-export --output type=local,dest=./contract-out .
FROM scratch AS contract-export
COPY --from=contract-builder /out/ /

FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS env
ARG USER_ID

# mailcap is used for content type (MIME type) detection
# tzdata is used for timezones info
RUN apk add --no-cache \
    ca-certificates \
    mailcap \
    tzdata && \
    update-ca-certificates && \
    adduser \
        --disabled-password \
        --gecos "" \
        --home "/nonexistent" \
        --shell "/sbin/nologin" \
        --no-create-home \
        --uid "${USER_ID}" \
        "appuser"

FROM scratch AS runtime

# Build Environment Args
ARG BINARY_NAME
ARG USER_ID
ARG GROUP_ID
ARG EXECUTION_DIRECTORY

ARG version=unknown
ARG release=unreleased

LABEL version=${version} \
      release=${release}

# Emitted verbatim by:
#
#   cargo run --features config-schema --example config-contract -- --format dockerfile
#
# Pasted, never retyped, and never hand-edited: a `LABEL` key cannot be interpolated from
# anything, so what makes these trustworthy is not how they were written but that CI compares the
# built image's config blob against the document from the same generator run — on every
# platform — before anything is attached to the digest or signed.

# The markers are the crate's own and are what the drift check cuts on. A substring test over
# the whole file — what this repository did before — passes an image whose block was pasted
# twice, and cutting by line count passes one that lost a label.
# terrace-config:labels:begin
LABEL dev.terrace.config.contract.version="1" \
      dev.terrace.config.contract.path="/config/contract.json" \
      dev.terrace.config.prefix="NETCUP_OFFER_BOT_"
# terrace-config:labels:end

COPY --from=env /etc/passwd /etc/passwd
COPY --from=env /etc/group /etc/group
COPY --from=env /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
COPY --from=env /usr/share/zoneinfo /usr/share/zoneinfo

# The offline copy of the contract, at the path `dev.terrace.config.contract.path` above names.
# Read by anything holding the image and no registry — `docker save`, `crane export`, an
# air-gapped mirror. The canonical copy is the OCI referrer attached to the pushed digest; this
# one costs a few kilobytes and removes the registry from the dependency list.
COPY --from=contract-builder /out/contract.json /config/contract.json

WORKDIR ${EXECUTION_DIRECTORY}
COPY --from=packer --chmod=555 /tmp/${BINARY_NAME} ./app

USER ${USER_ID}:${GROUP_ID}

ENTRYPOINT ["./app"]
