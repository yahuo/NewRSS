#!/bin/bash
# Builds the package in a fresh Arch container and leaves it beside the
# PKGBUILD. makepkg writes the build machine's installed packages and build
# path into the package, so one that gets published isn't built on a desktop
# directly. Needs podman.
set -euo pipefail

cd "$(dirname "$0")"
podman run --rm -v "$PWD:/packaging" docker.io/library/archlinux:latest bash -euc '
  pacman -Syu --noconfirm --needed base-devel
  # makepkg refuses to run as root.
  useradd -m builder
  install -o builder /packaging/PKGBUILD /home/builder/PKGBUILD
  cd /home/builder
  # omarchy comes from its own repository, which the image does not have.
  runuser -u builder -- makepkg --nodeps
  cp ./*.pkg.tar.zst /packaging/
'
