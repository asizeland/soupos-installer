#!/usr/bin/env bash
set -euo pipefail

[ "$(id -u)" = "0" ] || { echo "soupos-wifi: run as root" >&2; exit 1; }
command -v nmcli >/dev/null 2>&1 || { echo "soupos-wifi: nmcli not installed" >&2; exit 1; }

echo "Scanning for Wi-Fi networks..."
nmcli device wifi rescan 2>/dev/null || true
sleep 2
nmcli device wifi list

echo
printf 'SSID to connect to (exact name, or q to quit): '
IFS= read -r SSID
[ "$SSID" != "q" ] && [ -n "$SSID" ] || exit 0

printf 'Passphrase (input hidden; press Enter for an open network): '
IFS= read -rs PASS
echo

if [ -n "$PASS" ]; then
    nmcli device wifi connect "$SSID" password "$PASS"
else
    nmcli device wifi connect "$SSID"
fi

echo "Connected. Current addresses:"
ip -brief addr
echo "This profile is saved on the live session. soupos-install copies it to the installed target by default (unless --no-copy-wifi is passed)."
