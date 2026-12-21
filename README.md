<img src="assets/icon.png" width="170" height="170" alt="FineTune Dual Engine app icon" align="left"/>

<h3>FineTune Dual Engine</h3>

Per-app volume mixer, 4x audio booster, multi-device router, 10-band EQ, AutoEQ headphone correction, and ISO 226 loudness compensation for macOS — engineered with a **Dual-Engine CoreAudio Architecture** (**Zero-Dot HAL Driver** + **Process Tap Hot-Swap**) and **1-Click GitHub Releases OTA Updates**. Free and open-source under GPL-3.0.

<br clear="all"/>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPLv3-3a3a3c?style=for-the-badge&labelColor=1c1c1e" alt="License: GPL v3"></a>
  <a href="https://www.apple.com/macos/"><img src="https://img.shields.io/badge/macOS-15.4%2B-3a3a3c?style=for-the-badge&labelColor=1c1c1e&logo=apple&logoColor=white" alt="macOS 15.4+"></a>
  <img src="https://img.shields.io/badge/Privacy_Dots-Zero_(HAL_Engine)-30D158?style=for-the-badge&labelColor=1c1c1e" alt="Zero Privacy Dots">
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="assets/screenshot-main.png" alt="FineTune Dual Engine popup showing per-app volume control, multi-device output routing, AutoEQ headphone correction, and device-level volume sliders" width="700">
</p>
<p align="center">
  <img src="assets/screenshot-eq.png" alt="FineTune Dual Engine EQ panel with 10-band equalizer and presets" width="700">
</p>

## Why FineTune Dual Engine?

**FineTune Dual Engine** builds upon [Ronit Singh's FineTune](https://github.com/ronitsingh10/FineTune) (GPL-3.0) with a hot-swappable **Dual-Engine Audio Architecture** so macOS menu-bar privacy indicators (the purple screen/system-audio dot and orange microphone dot) remain strictly reserved for genuine recording sessions rather than staying permanently lit during everyday music or video playback:

| Capability | Engine 1: Zero-Dot HAL Driver (Default) | Engine 2: Process Tap (Driverless Option) |
| :--- | :--- | :--- |
| **Interception Mechanism** | Output-Only `AudioServerPlugIn` (`FineTuneHAL.driver`, 0 input streams) + Seatbelt-compatible Lock-Free SPMC Shared Memory + Pure-Output `AUHAL` | `AudioHardwareCreateProcessTap` + Private Aggregate Device |
| **System Audio / Screen TCC** | **None (0 prompts on launch)** | Required (`Screen & System Audio Recording`) |
| **Purple Menu-Bar Dot** | **Never triggered** | Lit whenever any app plays audio |
| **Orange Microphone Dot** | **Never triggered** (0 input streams in HAL & AUHAL) | Never triggered |
| **Native `F10–F12` Media Keys** | Works natively via HAL volume/mute forwarding (even without Accessibility TCC) | Requires Accessibility TCC event tap |
| **Calls / AirPods Passthrough** | 1-click **Direct Hardware Passthrough** (`bolt.horizontal.circle`) in menu bar | Disengages per-app taps |
| **DSP & Routing Parity** | 100% shared (4x Boost, 10-band EQ, AutoEQ, ISO 226 Loudness, Multi-Device Output) | 100% shared |

## Build & Install from Source (Xcode OR Standalone Command Line Tools)

**FineTune Dual Engine** compiles cleanly on macOS 15.4+ (including macOS 26 / 27) using **either** full `Xcode.app` **or** standalone `xcode-select --install` Command Line Tools (no 15 GB Xcode download required):

```bash
# 1. Verify C11 lock-free shared-memory ring buffer & +150 ppm crystal-drift ASRC servo
make test

# 2. Build & install FineTuneHAL.driver + SIGKILL fail-safe watchdog + /Applications/FineTune Dual Engine.app
make install
```

Or step-by-step:

```bash
make install-driver
make app
open "./build/FineTune Dual Engine.app"
```

To uninstall the HAL driver and immediately restore direct physical speaker output:

```bash
make uninstall-driver
```

## In-App Update Checking & 1-Click OTA Self-Update

**FineTune Dual Engine** includes a built-in GitHub Releases OTA updater (**Settings → Updates**):
- Automatically checks your configured GitHub repository (`owner/repo`, defaulting to `1To-5at0sh1/FineTune-Dual-Engine` and editable inside **Settings → Updates → OTA Update Source**) every 12 hours without requiring a paid Apple Developer certificate or Sparkle keypair.
- Displays an accent download indicator (`arrow.down.circle.fill`) in the menu-bar popup header whenever a newer release is available.
- **Update & Relaunch** streams the release `.zip` (or `.dmg`), verifies `FineTune Dual Engine.app`, clears quarantine attributes (`xattr -cr`), upgrades `FineTuneHAL.driver` automatically if the driver build version increased, atomically swaps the bundle in `/Applications/FineTune Dual Engine.app`, and relaunches.
- Pushing any `v*` tag (e.g. `git tag v1.9.9 && git push origin v1.9.9`) triggers `.github/workflows/release.yml` on GitHub Actions to compile Universal binaries and publish `FineTune-Dual-Engine-v<VER>-macOS.zip`, `FineTune-Dual-Engine-v<VER>.dmg`, and `SHA256SUMS.txt` automatically.

## Core Features

- **Per-app volume & 4x boost** — Independent sliders, mute, and 2x / 3x / 4x gain presets per application, plus pinned & ignored app management.
- **Multi-device output & smart routing** — Route different apps to different speakers/DACs or stream to multiple outputs simultaneously with automatic device-priority fallback and reconnection memory.
- **10-band EQ, AutoEQ & ISO 226 loudness** — 20 built-in presets, custom user presets, thousands of AutoEQ headphone correction profiles, and ISO 226:2023 equal-loudness compensation.
- **Hardware / DDC / Software volume control** — Controls internal speakers, external monitors (DDC), USB DACs, and Bluetooth headphones with optional Tahoe or Classic Volume HUD and full keyboard navigation.
- **SIGKILL Fail-Safe Watchdog (`finetune-audio-ctl`)** — Lightweight user `LaunchAgent` that automatically restores macOS Default Output to your physical speakers within 2.5 seconds if the app is ever force-killed, plus live CLI diagnostics (`finetune-audio-ctl --status`).

## Documentation

- **[AutoEQ & Headphone Correction](guide/autoeq.md)**
- **[URL Schemes](guide/url-schemes.md)** (`finetune://` and `finetune-dual-engine://`)
- **[Troubleshooting](guide/troubleshooting.md)**

## Credits & License

- **Upstream Project**: Derived from [FineTune](https://github.com/ronitsingh10/FineTune) by **Ronit Singh** (`© 2026 Ronit Singh`).
- **License**: Distributed under the [GNU General Public License v3.0 (GPL-3.0)](LICENSE).
