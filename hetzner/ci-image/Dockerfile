# Image for all Forgejo Actions jobs on tktie (runner labels ubuntu-latest and
# debian-latest). Add whatever CI jobs need here; after a NixOS switch the
# image is rebuilt automatically, and weekly with fresh base and packages.
# See ../forgejo-runner.nix.
FROM node:22-bookworm

# Lets the build service remove old versions of this image, and only those.
LABEL de.tktie.ci-image=true

# Vulkan on the CPU (Mesa lavapipe) for headless rendering tests;
# vulkaninfo --summary should show an llvmpipe device.
# zstd: actions/cache compresses with zstd when it is installed (multi-threaded,
# much faster than its gzip fallback).
# pkg-config, libasound2-dev: to build Rust audio crates (cpal, kira).
RUN apt-get update \
 && apt-get install -y --no-install-recommends mesa-vulkan-drivers libvulkan1 vulkan-tools zstd \
      pkg-config libasound2-dev \
 && rm -rf /var/lib/apt/lists/*

# Rust via rustup, in root's home like a rustup install inside a job (jobs run
# as root with HOME=/root). The preinstalled toolchain saves jobs from
# downloading or restoring it; a project that pins another version in
# rust-toolchain.toml still gets it installed by rustup on first use.
ARG RUST_TOOLCHAIN=1.100.1
ENV PATH=/root/.cargo/bin:$PATH
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
    | sh -s -- -y --no-modify-path --profile minimal \
        --default-toolchain ${RUST_TOOLCHAIN} --component rustfmt,clippy \
 && rustup --version && cargo --version
