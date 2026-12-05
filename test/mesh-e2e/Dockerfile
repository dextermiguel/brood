# A real Brood server daemon in a container, built from source.
#
# Deliberately not the published Dockerfile: that one cuts a Burrito release
# (downloads Zig, cross-links an ERTS) which takes minutes and proves nothing
# this test needs. What matters here is two genuine daemons, on a real Docker
# bridge network, speaking the real mesh protocol over real sockets.
FROM hexpm/elixir:1.20.3-erlang-29.0.5-debian-bookworm-20260803-slim

RUN apt-get update \
    && apt-get install --yes --no-install-recommends build-essential ca-certificates git \
    && find /var/lib/apt/lists -mindepth 1 -delete

WORKDIR /src/server
COPY server/mix.exs server/mix.lock ./
RUN mix local.hex --force && mix local.rebar --force && MIX_ENV=prod mix deps.get

COPY server/config ./config
COPY server/lib ./lib
COPY server/priv ./priv
RUN MIX_ENV=prod mix compile

ENV MIX_ENV=prod \
    BROOD_STATE_DIR=/var/lib/brood \
    BROOD_PROJECT_ROOT=/workspace \
    BROOD_MESH_LISTEN=0.0.0.0 \
    BROOD_MESH_PORT=3032 \
    BROOD_MESH_DISCOVER_TAILSCALE=0 \
    ELIXIR_ERL_OPTIONS=+fnu

RUN mkdir -p /var/lib/brood /workspace
WORKDIR /src/server
