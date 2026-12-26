# Linux image for the Djehuty tests. Same tools as the test-linux job in CI.
FROM debian:trixie-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends zsh python3 git curl xz-utils ca-certificates procps \
 && rm -rf /var/lib/apt/lists/*

# Keep this the same as minimum_zig_version in build.zig.zon.
ARG ZIG=0.17.1
RUN curl -fsSL "https://ziglang.org/download/${ZIG}/zig-$(uname -m)-linux-${ZIG}.tar.xz" | tar -xJ -C /opt \
 && ln -s "/opt/zig-$(uname -m)-linux-${ZIG}/zig" /usr/local/bin/zig
