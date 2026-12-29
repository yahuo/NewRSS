#!/bin/bash
# Adds a built package to the r12a pacman repository, which is the assets of
# the "pacman" release of ssdev-labs/homebrew-tap. It does on this machine what
# the publish job of that repository's publish-pacman.yml does on GitHub
# Actions. Run it on Arch with a gh login that may write to the tap:
#
#   ./build.sh && ./publish.sh newrss-reader-*.pkg.tar.zst
set -euo pipefail

tap=ssdev-labs/homebrew-tap
tag=pacman
name=r12a
package=$(realpath "${1:?usage: publish.sh <package.pkg.tar.zst>}")
file=$(basename "$package")
pkgname=$(bsdtar -xOf "$package" .PKGINFO | awk -F ' = ' '$1 == "pkgname" { print $2 }')

# Every publish rewrites the same database, and the workflow's concurrency
# group knows nothing about a run made here.
if gh run list --repo "$tap" --workflow publish-pacman.yml --json status --jq '.[].status' | grep -qv completed; then
  echo "publish-pacman.yml is running in $tap; publish when it is done" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
cp "$package" .
gh release download "$tag" --repo "$tap" --pattern "$name.db.tar.gz" --pattern "$name.files.tar.gz"
old=$(bsdtar -xOf "$name.db.tar.gz" |
  awk -v name="$pkgname" '/^%FILENAME%$/ { getline file } /^%NAME%$/ { getline n; if (n == name) print file }')

repo-add "$name.db.tar.gz" "$file"
# Release assets can't be symlinks, so the database names repo-add links are copies.
cp --remove-destination "$name.db.tar.gz" "$name.db"
cp --remove-destination "$name.files.tar.gz" "$name.files"

# The package goes up before the database that names it, and the old package
# comes down only after the database stops naming it.
gh release upload "$tag" --repo "$tap" --clobber "$file"
gh release upload "$tag" --repo "$tap" --clobber "$name.db" "$name.db.tar.gz" "$name.files" "$name.files.tar.gz"
if [[ -n $old && $old != "$file" ]]; then
  gh release delete-asset "$tag" "$old" --repo "$tap" --yes
fi
