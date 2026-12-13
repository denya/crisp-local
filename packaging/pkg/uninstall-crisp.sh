#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
case "$#:${1:-}" in
  0:) purge=no ;;
  1:--purge) purge=yes ;;
  *) echo "Usage: $0 [--purge]" >&2; exit 64 ;;
esac
uid=$(id -u)
if [ "$uid" -eq 0 ]; then
  echo "Run this as your normal user. You will be asked for administrator access." >&2
  exit 1
fi
agent="$HOME/Library/LaunchAgents/app.crisp-local.menubar.plist"
data="$HOME/Library/Application Support/CrispLocal"
driver=/Library/Audio/Plug-Ins/HAL/CrispVirtualAudio.driver

echo "Removing Crisp Local and its virtual driver will briefly interrupt audio."
if [ "$purge" = no ] && [ -d "$data" ] && [ -t 0 ]; then
  printf 'Also delete your Crisp Local settings and data in %s? [y/N] ' "$data"
  read -r answer || answer=
  case "$answer" in y|Y|yes|YES|Yes) purge=yes ;; esac
fi

sudo -v
launchctl bootout "gui/$uid/app.crisp-local.menubar" 2>/dev/null || true
rm -f "$agent"
pkill -u "$uid" -f '^/Applications/Crisp\.app/Contents/MacOS/Crisp( |$)' || true
pkill -u "$uid" -f '^/Applications/Crisp\.app/Contents/Helpers/crisp-df-native( |$)' || true
for helper in /Applications/Crisp.app/Contents/Helpers/crisp-mic-alias \
              /Applications/Crisp.app/Contents/Helpers/crisp-speaker-alias; do
  if [ -x "$helper" ]; then
    "$helper" remove || echo "Warning: could not remove an audio alias." >&2
  fi
done
sudo rm -rf /Applications/Crisp.app "$driver"
sudo /usr/sbin/pkgutil --forget app.crisp-local.menubar.pkg >/dev/null 2>&1 || true
sudo /usr/sbin/pkgutil --forget app.crisp-local.driver.pkg >/dev/null 2>&1 || true
sudo killall -9 coreaudiod || true
if [ "$purge" = yes ]; then
  rm -rf "$data"
elif [ -d "$data" ]; then
  echo "Kept your data in $data."
fi
echo "Crisp Local and its audio driver have been removed."
