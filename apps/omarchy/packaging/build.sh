#!/bin/bash
# Builds the package in a fresh Arch container and leaves it beside the
# PKGBUILD. makepkg writes the build machine's installed packages and build
# path into the package, so one that gets published isn't built on a desktop
# directly. Needs podman.
set -euo pipefail

cd "$(dirname "$0")"
# The source is the commit that is checked out: what is not committed is not
# packaged. The scripts for a video's subtitles are the Apple apps' own.
git -C ../../.. archive --prefix=newrss-reader/ -o apps/omarchy/packaging/newrss-reader.tar.gz HEAD \
  apps/omarchy apps/apple/NewRSS/Subtitles
podman run --rm -v "$PWD:/packaging" docker.io/library/archlinux:latest bash -euc '
  # Omarchy installs from its own snapshot of Arch, and the app has to be
  # built against the Qt of that snapshot, not a newer one.
  echo "Server = https://stable-mirror.omarchy.org/\$repo/os/\$arch" > /etc/pacman.d/mirrorlist
  pacman -Syuu --noconfirm --needed base-devel cmake qt6-base qt6-declarative qt6-webengine
  # makepkg refuses to run as root.
  useradd -m builder
  install -o builder -m644 /packaging/PKGBUILD /packaging/newrss-reader.tar.gz /home/builder/
  cd /home/builder
  # omarchy comes from its own repository, which the image does not have, so
  # makepkg cannot check the dependencies: what the build needs is installed above.
  runuser -u builder -- makepkg --nodeps
  cp ./*.pkg.tar.zst /packaging/
'
