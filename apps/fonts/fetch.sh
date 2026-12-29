#!/bin/sh
# Downloads the typefaces the readers use into a folder: LXGW WenKai for
# Chinese and JetBrains Mono for Latin text. Both are licensed under the SIL
# Open Font License 1.1. They are fetched rather than kept in this repository
# because of their size (about 53 MB).
#
#   fetch.sh <folder> [name-prefix]
set -eu

dir=${1:?usage: fetch.sh <folder> [name-prefix]}
only=${2:-}
wenkai=https://github.com/lxgw/LxgwWenKai/releases/download/v1.530
jetbrains=https://raw.githubusercontent.com/JetBrains/JetBrainsMono/v2.304/fonts/ttf

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

mkdir -p "$dir"
while read -r sum base name; do
  case $name in "$only"*) ;; *) continue ;; esac
  file=$dir/$name
  if [ -f "$file" ] && [ "$(sha256 "$file")" = "$sum" ]; then continue; fi
  echo "$name"
  curl -fL --retry 3 -sS -o "$file.part" "$base/$name"
  if [ "$(sha256 "$file.part")" != "$sum" ]; then
    rm -f "$file.part"
    echo "checksum mismatch: $name" >&2
    exit 1
  fi
  mv "$file.part" "$file"
done <<EOF_FONTS
2d73eea94ad808999d90c0000c239a84a33b09d4bc6ab6c5b8bbf1eda8a7fc8b $wenkai LXGWWenKai-Regular.ttf
f4b8a34d1f838fe411540cb7c97b1c384ac9738a876c4104500bc42508b2312a $wenkai LXGWWenKai-Medium.ttf
a0bf60ef0f83c5ed4d7a75d45838548b1f6873372dfac88f71804491898d138f $jetbrains JetBrainsMono-Regular.ttf
1b3bfa1ed5665a4ce3f9feb68d2d4e40e70bf8b4b7d9a3edd418f321b4e166a0 $jetbrains JetBrainsMono-SemiBold.ttf
5590990c82e097397517f275f430af4546e1c45cff408bde4255dad142479dcb $jetbrains JetBrainsMono-Bold.ttf
9d0a1f7a708e6af183f1193b7e81d40da294f5c67682c085d8401c60aac8ded4 $jetbrains JetBrainsMono-Italic.ttf
4039d5ce0ed225bf9c8b2c8c6436290ae2f356b7e90d70fa666227238324aa3b $jetbrains JetBrainsMono-BoldItalic.ttf
EOF_FONTS
