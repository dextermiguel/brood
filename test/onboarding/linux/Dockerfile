FROM golang:1.27.4-bookworm AS go

FROM hexpm/elixir:1.20.3-erlang-29.0.5-debian-bookworm-20260803-slim AS build

RUN apt-get update \
    && apt-get install --yes --no-install-recommends ca-certificates curl git make xz-utils \
    && rm -rf /var/lib/apt/lists/*
COPY --from=go /usr/local/go /usr/local/go
ENV PATH=/usr/local/go/bin:/opt/zig:$PATH

ARG TARGETARCH
RUN curl --fail --location --silent --show-error \
      "https://ziglang.org/download/0.16.0/zig-$(if [ "$TARGETARCH" = arm64 ]; then printf aarch64; else printf x86_64; fi)-linux-0.16.0.tar.xz" \
      --output /tmp/zig.tar.xz \
    && mkdir /opt/zig \
    && tar --extract --xz --file /tmp/zig.tar.xz --strip-components=1 --directory /opt/zig \
    && rm /tmp/zig.tar.xz

WORKDIR /src
COPY . .

RUN mix local.hex --force \
    && mix local.rebar --force \
    && cd server \
    && MIX_ENV=prod mix deps.get \
    && mkdir -p deps/burrito/src \
    && curl --fail --location --silent --show-error \
      'https://beam-machine-universal.b-cdn.net/musl/libc-musl-71c35316aff45bbfd243d8eb9bfc4a58b6eb97cee09514cd2030e145b68107fb.so?please-respect-my-bandwidth-costs=thank-you' \
      --output deps/burrito/src/musl-runtime.so \
    && MIX_ENV=prod BURRITO_TARGET="linux_$TARGETARCH" BURRITO_CUSTOM_ERTS="$(../scripts/host-erts-dir.sh)" mix release --overwrite \
    && cd .. \
    && mkdir -p client/cmd/brood/internal \
    && cp "server/burrito_out/brood_server_linux_$TARGETARCH" client/cmd/brood/internal/brood-server \
    && cd client \
    && CGO_ENABLED=0 GOOS=linux GOARCH="$TARGETARCH" go build -tags packaged -trimpath -ldflags='-s -w' -o /brood ./cmd/brood

FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install --yes --no-install-recommends ca-certificates libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --uid 10001 brood
COPY --from=build /brood /usr/local/bin/brood
COPY test/onboarding/linux/smoke.sh /usr/local/bin/brood-onboarding-smoke
RUN chmod 0755 /usr/local/bin/brood /usr/local/bin/brood-onboarding-smoke

USER brood
ENV HOME=/home/brood \
    BROOD_STATE_DIR=/home/brood/.brood \
    ELIXIR_ERL_OPTIONS=+fnu

ENTRYPOINT ["/usr/local/bin/brood-onboarding-smoke"]
