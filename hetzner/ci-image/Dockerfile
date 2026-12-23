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
# pkg-config, libclang-dev and the ALSA, PipeWire, JACK and D-Bus headers: to
# build Rust audio crates (cpal, kira). The sound servers are for tests, which
# start them themselves and play into a virtual device.
# xvfb (virtual screen, use xvfb-run) and xdotool (key presses, mouse clicks):
# for tests that run a game in a window. The X11 libraries are the ones winit
# loads at run time.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends mesa-vulkan-drivers libvulkan1 vulkan-tools zstd \
      pkg-config libclang-dev \
      libasound2-dev libpipewire-0.3-dev libjack-jackd2-dev libdbus-1-dev \
      pipewire pipewire-pulse wireplumber jackd2 \
      xvfb xauth xdotool \
      libx11-xcb1 libxcursor1 libxi6 libxrandr2 libxkbcommon0 libxkbcommon-x11-0 \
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

# A Wayland session without a screen, for tests that run a game in a window:
#   WLR_BACKENDS=headless WLR_RENDERER=pixman sway -c <config>
# with XDG_RUNTIME_DIR set. grim takes pictures, wtype presses keys (start with
# a pause, `wtype -s 300 -k Down`, so programs notice the new keyboard), and
# ./wl-mouse is a mouse; without it, programs ignore swaymsg's mouse commands.
# ./sway is a wrapper, because jobs run as root.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      sway grim wtype wayland-utils \
 && rm -rf /var/lib/apt/lists/*
COPY --chmod=755 sway wl-mouse /usr/local/bin/
