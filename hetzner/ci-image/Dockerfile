# Image for all Forgejo Actions jobs on tktie (runner labels ubuntu-latest and
# debian-latest). Add whatever CI jobs need here; after a NixOS switch the
# image is rebuilt automatically, and weekly with fresh base and packages.
# See ../forgejo-runner.nix.
FROM node:22-bookworm

# Lets the build service remove old versions of this image, and only those.
LABEL de.tktie.ci-image=true

# Vulkan on the CPU (Mesa lavapipe) for headless rendering tests;
# vulkaninfo --summary should show an llvmpipe device.
RUN apt-get update \
 && apt-get install -y --no-install-recommends mesa-vulkan-drivers libvulkan1 vulkan-tools \
 && rm -rf /var/lib/apt/lists/*
