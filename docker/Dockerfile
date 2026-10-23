# SPDX-License-Identifier: GPL-3.0-or-later
#
# Linux build environment with the Rust version from rust-toolchain.toml. Use it through the
# Makefile (`make test`, `make lint`, `make shell`), which passes RUST_VERSION.

ARG RUST_VERSION
FROM rust:${RUST_VERSION}-slim-trixie

# git: the core runs it, and its tests compare against it. openssh-client: ssh-keygen, for the
# commit signing tests.
RUN apt-get update \
    && apt-get install --yes --no-install-recommends git ca-certificates openssh-client \
    && rm -rf /var/lib/apt/lists/* \
    && rustup component add rustfmt clippy

# Caches live in a named volume mounted here. Docker copies this directory's permissions into the
# volume when it is first created, so the container can run as the host user.
RUN mkdir -p /cache && chmod 1777 /cache
ENV CARGO_HOME=/cache/cargo \
    CARGO_TARGET_DIR=/cache/target \
    HOME=/cache/home \
    RUSTUP_AUTO_INSTALL=0

# The container runs as the host user, whose id varies, so the entrypoint gives it an account at
# start (ssh-keygen needs one). That needs a writable /etc/passwd, which is fine in a build image.
RUN chmod 0666 /etc/passwd
COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

WORKDIR /workspace
