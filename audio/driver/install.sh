#!/bin/sh
# Run explicitly from Terminal. Replaces only the Crisp driver.
set -eu
cd "$(dirname "$0")"
make test
bundle=CrispVirtualAudio.driver
hal=/Library/Audio/Plug-Ins/HAL
echo "Installing $bundle will interrupt all audio on this Mac."
sudo -v
sudo mkdir -p "$hal"
stage=$(sudo mktemp -d "$hal/.crisp.XXXXXXXX")
cleanup() {
    # The staging directory is root-only. Preserve the old bundle on interruption.
    if [ ! -e "$hal/$bundle" ] && sudo test -e "$stage/previous"; then
        sudo mv "$stage/previous" "$hal/$bundle" || return 1
    fi
    sudo rm -rf "$stage"
}
trap cleanup EXIT
sudo ditto ".build/$bundle" "$stage/$bundle"
sudo chown -R root:wheel "$stage/$bundle"
sudo chmod -R 755 "$stage/$bundle"
sudo codesign --verify --strict --deep "$stage/$bundle"
if [ -e "$hal/$bundle" ]; then
    sudo mv "$hal/$bundle" "$stage/previous"
fi
sudo mv "$stage/$bundle" "$hal/$bundle"
sudo killall -9 coreaudiod
