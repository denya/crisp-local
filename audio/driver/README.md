# Crisp Virtual Audio

This directory is an MIT-licensed C11 HAL plug-in for macOS. It links only system frameworks and libSystem. Each device has one interleaved Float32 stereo stream.

| Bus | Output device (writer) | Input device (reader) |
| --- | --- | --- |
| Outgoing | Crisp Mic Sink · `app.crisp-local.driver.mic-sink` | Crisp Microphone · `app.crisp-local.driver.mic` |
| Incoming | Crisp Speaker · `app.crisp-local.driver.speaker` | Crisp Speaker Tap · `app.crisp-local.driver.speaker-tap` |

Select **Crisp Microphone** and **Crisp Speaker** in the call app. Keep macOS defaults on physical devices. Sink and Tap are for the helpers. In particular, anything played to Sink can reach the call. Device separation does not cancel acoustic echo.

The macOS SDK's `AudioHardwareBase.h` documents that `kAudioDevicePropertyIsHidden` removes devices from `kAudioHardwarePropertyDevices`. Both [cpal 0.15.3](https://github.com/RustAudio/cpal/blob/v0.15.3/src/host/coreaudio/macos/enumerate.rs) and [PortAudio 19.7](https://github.com/PortAudio/portaudio/blob/v19.7.0/src/hostapi/coreaudio/pa_mac_core.c#L322-L345) enumerate that list. All four endpoints therefore remain visible. Hiding the helper endpoints would require UID-based opening throughout the app and both engines.

## Local verification

From the repository root, run `make -C audio/driver test` and `./apps/CrispMenuBar/Tests/run.sh`. Neither installs anything. The default build produces an ad-hoc signed universal bundle in `.build/CrispVirtualAudio.driver`. Use `make -C audio/driver ARCHS=arm64 test` for Apple Silicon only.

Each bus uses a shared host-time anchor, independent of the order in which the endpoints start. HAL mixes producers into one WriteMix. ReadInput indexes by absolute sample time. Each of 65,536 slots has an atomic stereo pair and a frame tag. Missing, invalidated, stale and stopped data reads as silence. Rate changes request host approval for both endpoints. Until their rates agree, reads are silent. If the host aborts one change, set the same supported rate again on both endpoints. The default is 48 kHz.

## Code Signing, Permissions & CoreAudio Restart

- **Local builds (no Developer ID required):** `./audio/driver/build.sh` compiles a universal (`arm64` + `x86_64`) userspace `AudioServerPlugIn` bundle and applies an **ad-hoc signature** (`codesign --force --deep --sign -`). On Apple Silicon macOS (14+), `coreaudiod` loads locally built, ad-hoc signed HAL plug-ins without an Apple Developer ID, notarization, kext, or DriverKit entitlement.
- **External distribution:** Only if you distribute a prebuilt `.driver` / `.pkg` over the internet to other Macs (triggering Gatekeeper quarantine), sign with an Apple Developer ID Application/Installer certificate and notarize before shipping.
- **Sandbox & filesystem ownership:** `coreaudiod` runs inside a strict macOS sandbox, so `Info.plist` sets `AudioServerPlugIn_SandboxSafe = true` and `./audio/driver/install.sh` installs the bundle into `/Library/Audio/Plug-Ins/HAL/CrispVirtualAudio.driver` owned by `root:wheel` with mode `755` (`sudo` required once).
- **Restarting CoreAudio (no reboot required):** `install.sh` finishes with `sudo killall -9 coreaudiod`. `launchd` respawns `coreaudiod` automatically in <1 second and registers `Crisp Microphone` and `Crisp Speaker` immediately. Rebooting is only a fallback if a running call app holds a stale device handle.

## Installation and release checks

End calls first. Quit any old alias-based helpers and Crisp before manual installation to avoid duplicate device names. Run `./audio/driver/install.sh` in Terminal or choose **Install Crisp Audio Driver…** in Crisp's Devices & Routing settings. The installer rebuilds and tests locally, asks for administrator privileges and restarts coreaudiod, interrupting audio system-wide. `./audio/driver/uninstall.sh` removes only the Crisp driver and restarts audio. Neither script changes BlackHole or system defaults.

After installation, reopen Crisp and the call app. Check both native connection labels, endpoint directions and names, idle wake-up and bypass, volume keys and mute, then test both directions with headphones. Re-select the native devices if the call app cached old aggregate UIDs. Verify fallback with the native driver absent and the BlackHole cables present. The in-process tests cannot verify these macOS and client behaviors. Distribution beyond a local development build needs a separate signing and release review.
