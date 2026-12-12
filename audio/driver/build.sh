#!/bin/sh
set -eu
cd "$(dirname "$0")"
SIGN_ID=${CRISP_SIGN_IDENTITY:--}
if [ "$#" = 2 ] && [ "$1" = --sign ]; then
    SIGN_ID=$2
elif [ "$#" != 0 ]; then
    echo "Usage: $0 [--sign IDENTITY]" >&2
    exit 64
fi
BUNDLE=.build/CrispVirtualAudio.driver
# The Makefile builds and verifies an ad-hoc bundle for local tests.
make all
if [ "$SIGN_ID" != - ]; then
    codesign --force --timestamp --sign "$SIGN_ID" "$BUNDLE"
    codesign --verify --strict --deep "$BUNDLE"
fi
