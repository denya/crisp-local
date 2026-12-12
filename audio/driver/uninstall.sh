#!/bin/sh
set -eu
driver=/Library/Audio/Plug-Ins/HAL/CrispVirtualAudio.driver
if [ -e "$driver" ]; then
    echo "Removing $driver will interrupt all audio on this Mac."
    sudo rm -rf "$driver"
    sudo killall -9 coreaudiod
fi
