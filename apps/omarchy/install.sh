#!/bin/sh
# Installs or updates the reader as an Omarchy shell plugin and puts it into
# the app launcher. Run it on the Omarchy desktop; it needs Omarchy 4 with its
# Quickshell shell, python3 and curl.
set -eu

id=newrss.reader
here=$(cd "$(dirname "$0")" && pwd)
plugin=${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/plugins/$id
entry=${XDG_DATA_HOME:-$HOME/.local/share}/applications/NewRSS.desktop

omarchy plugin validate "$here/plugin"
mkdir -p "$plugin" "$(dirname "$entry")"
cp -R "$here/plugin/." "$plugin/"
# Chinese is set in LXGW WenKai, which the plugin loads from its own folder.
sh "$here/../fonts/fetch.sh" "$plugin/fonts" LXGWWenKai

cat > "$entry" <<EOF
[Desktop Entry]
Version=1.0
Name=NewRSS
Comment=RSS and YouTube subscriptions
Exec=omarchy-shell shell summon $id ""
Terminal=false
Type=Application
Icon=application-rss+xml
EOF

# The shell takes a few seconds to take in a plugin folder that just appeared,
# longer than it is given to answer by default.
export OMARCHY_SHELL_IPC_TIMEOUT=30s
omarchy-shell shell rescanPlugins >/dev/null
omarchy plugin enable "$id"
echo "Open NewRSS from the app launcher, or bind a key to: omarchy-shell shell summon $id \"\""
