# syntax=docker/dockerfile:1.7

ARG GO_IMAGE=golang:1.27.4-bookworm
# ERTS is taken from this image. It must stay on Debian bookworm (glibc 2.36)
# so the packaged daemon boots on official Terminal-Bench task images.
# Ubuntu noble's OTP needs GLIBC_2.38 and dies on bookworm.
ARG ELIXIR_IMAGE=hexpm/elixir:1.20.3-erlang-29.0.5-debian-bookworm-20260803-slim
ARG RUNTIME_IMAGE=ubuntu:noble

FROM ${GO_IMAGE} AS healthcheck-build
WORKDIR /src
COPY docker/gateway-healthcheck/ ./
ARG TARGETOS=linux
ARG TARGETARCH
RUN mkdir -p /out \
    && CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go test ./... \
    && go build -trimpath -ldflags='-s -w' -o /out/brood-gateway-healthcheck .

# The Claude Code provider launches `brood __mcp_stdio` as its MCP bridge, so
# the daemon needs Brood Agent's own client binary on PATH to use that provider at
# all. This is Brood Agent's software, unlike the vendor CLIs, which are installed on
# demand into the state volume rather than redistributed in this image.
FROM ${GO_IMAGE} AS client-build
WORKDIR /src
COPY client/ ./
ARG TARGETOS=linux
ARG TARGETARCH
# The embedded-server placeholder satisfies the packaged build's go:embed. It
# stays empty on purpose: this binary is only ever used as the MCP bridge
# (`brood __mcp_stdio`), never to launch a daemon — the container already runs
# one. Building packaged keeps its state-dir and update semantics identical to
# a released terminal, which fails closed without BROOD_CLIENT_EXECUTABLE.
ARG BROOD_VERSION=dev
RUN mkdir -p /out cmd/brood/internal \
    && touch cmd/brood/internal/brood-server \
    && CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -tags packaged -ldflags="-s -w -X main.version=${BROOD_VERSION}" -o /out/brood ./cmd/brood

FROM ${ELIXIR_IMAGE} AS server-build

RUN apt-get update \
    && apt-get install --yes --no-install-recommends ca-certificates curl xz-utils \
    && find /var/lib/apt/lists -mindepth 1 -delete

ARG TARGETARCH
ARG ZIG_VERSION=0.16.0
ENV PATH=/opt/zig:${PATH}
RUN case "${TARGETARCH}" in \
      amd64) zig_arch=x86_64 ;; \
      arm64) zig_arch=aarch64 ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl --fail --location --silent --show-error \
      "https://ziglang.org/download/${ZIG_VERSION}/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz" \
      --output /tmp/zig.tar.xz \
    && mkdir /opt/zig \
    && tar --extract --xz --file /tmp/zig.tar.xz --strip-components=1 --directory /opt/zig \
    && rm /tmp/zig.tar.xz

WORKDIR /src
COPY server/mix.exs server/mix.lock server/
RUN mix local.hex --force \
    && mix local.rebar --force \
    && cd server \
    && MIX_ENV=prod mix deps.get

COPY server/config server/config
COPY server/lib server/lib
COPY server/priv server/priv
COPY scripts/host-erts-dir.sh scripts/host-erts-dir.sh
RUN case "${TARGETARCH}" in \
      amd64) musl_hash=71c35316aff45bbfd243d8eb9bfc4a58b6eb97cee09514cd2030e145b68107fb ;; \
      arm64) musl_hash=6b558025200a5ed1308e2ce2675217afec71b6c5a9d561e52262ca948d59905e ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && mkdir -p server/deps/burrito/src \
    && curl --fail --location --silent --show-error \
      "https://beam-machine-universal.b-cdn.net/musl/libc-musl-${musl_hash}.so?please-respect-my-bandwidth-costs=thank-you" \
      --output server/deps/burrito/src/musl-runtime.so \
    && cd server \
    && MIX_ENV=prod BURRITO_TARGET="linux_${TARGETARCH}" \
      BURRITO_CUSTOM_ERTS="$(../scripts/host-erts-dir.sh)" \
      mix release --overwrite \
    && cp "burrito_out/brood_server_linux_${TARGETARCH}" /tmp/brood-server

FROM ${RUNTIME_IMAGE} AS runtime

LABEL org.opencontainers.image.source="https://github.com/dextermiguel/brood" \
      org.opencontainers.image.description="Brood Agent isolated Elixir daemon container" \
      org.opencontainers.image.licenses="MIT"

# curl is here so `brood daemon install` can run a vendor's official installer
# into the state volume. Brood Agent does not ship those CLIs: this image is
# published, and baking third-party binaries into it would make Brood Agent their
# redistributor and pin their release cadence to Brood Agent's image tags.
RUN apt-get update \
    && apt-get install --yes --no-install-recommends ca-certificates curl git libssl3t64 tini \
    && find /var/lib/apt/lists -mindepth 1 -delete \
    && useradd --create-home --uid 10001 --shell /usr/sbin/nologin brood \
    && install --directory --owner=brood --group=brood --mode=0700 \
      /var/lib/brood /var/lib/brood/xdg /var/lib/brood/home /workspace

COPY --from=server-build --chmod=0755 /tmp/brood-server /usr/local/bin/brood-server
COPY --from=client-build --chmod=0755 /out/brood /usr/local/bin/brood
COPY --from=healthcheck-build --chmod=0755 /out/brood-gateway-healthcheck /usr/local/bin/brood-gateway-healthcheck
COPY --chmod=0755 docker/entrypoint.sh /usr/local/bin/brood-container-entrypoint

USER 10001:10001
# HOME lives in the state volume, not in an image layer: another tool's login
# (~/.codex/auth.json, ~/.grok/auth.json) and any CLI installed by `brood
# daemon install` land under it, and both must survive replacing this image.
#
# PATH picks up that volume's bin directories for the same reason. Note
# BROOD_CLIENT_EXECUTABLE stays unset even though `brood` is now on PATH:
# Update reads only that variable, so terminal self-update still fails closed
# inside the container while the MCP bridge can resolve the binary.
ENV HOME=/var/lib/brood/home \
    PATH=/var/lib/brood/home/.local/bin:/var/lib/brood/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    BROOD_STATE_DIR=/var/lib/brood \
    BROOD_PROJECT_ROOT=/workspace \
    XDG_DATA_HOME=/var/lib/brood/xdg \
    ERL_CRASH_DUMP=/var/lib/brood/erl_crash.dump \
    ELIXIR_ERL_OPTIONS=+fnu \
    BROOD_GATEWAY_ADDRESS=ws://127.0.0.1:7777/socket \
    BROOD_GATEWAY_INSECURE=1
WORKDIR /workspace

ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/usr/local/bin/brood-container-entrypoint"]
HEALTHCHECK --interval=10s --timeout=5s --start-period=20s --retries=6 \
  CMD ["/usr/local/bin/brood-gateway-healthcheck"]
