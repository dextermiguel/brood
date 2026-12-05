# linux-amd64 package builder. ERTS comes from this image's OTP, which is
# Debian bookworm (glibc 2.36) so beam.smp boots on official Terminal-Bench
# task images. Do not switch this back to Ubuntu noble.
FROM hexpm/elixir:1.20.3-erlang-29.0.5-debian-bookworm-20260803-slim

ENV DEBIAN_FRONTEND=noninteractive \
    MIX_ENV=prod \
    GOTOOLCHAIN=local \
    BROOD_FORCE_HOST_ERTS=1

RUN apt-get update \
    && apt-get install --yes --no-install-recommends ca-certificates curl git make unzip xz-utils \
    && find /var/lib/apt/lists -mindepth 1 -delete

RUN curl -fsSL https://go.dev/dl/go1.27.4.linux-amd64.tar.gz \
      | tar -C /usr/local -xz
ENV PATH=/usr/local/go/bin:/root/go/bin:$PATH

RUN curl -fsSL https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz \
      | tar -C /usr/local -xJ \
 && ln -sf /usr/local/zig-x86_64-linux-0.16.0/zig /usr/local/bin/zig

# Bun 1.3.14 for the web bundle (make web-build -> cd ui && bun install/build).
# Pinned to the version that generated ui/bun.lock so --frozen-lockfile agrees.
RUN curl -fsSL https://bun.sh/install | bash -s "bun-v1.3.14"
ENV PATH=/root/.bun/bin:$PATH

WORKDIR /src
COPY Makefile /src/Makefile
COPY scripts /src/scripts
COPY server /src/server
COPY client /src/client
COPY ui /src/ui

ARG BROOD_VERSION=dev
RUN make package-linux-amd64 BROOD_VERSION=${BROOD_VERSION}

RUN mkdir -p /out \
    && cp dist/brood-linux-amd64 /out/brood-linux-amd64
