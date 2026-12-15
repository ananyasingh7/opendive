# OpenDive

> [!IMPORTANT]
> **EDUCATIONAL & RESEARCH PURPOSES ONLY — NON-AFFILIATION & LEGAL DISCLAIMER**
>
> - **Educational Project Only:** OpenDive is an independent, non-commercial, experimental software project created strictly for **educational, learning, and research purposes**.
> - **No Affiliation or Endorsement:** This project is **not affiliated with, endorsed by, sponsored by, authorized by, or associated with OpenAI, L.L.C.** (or DeepSeek, OpenRouter, Anthropic, or Apple Inc.).
> - **Clean-Room Independent Implementation:** OpenDive is written 100% from scratch using public macOS system frameworks (SwiftUI, ScreenCaptureKit, Accessibility, CoreGraphics, AVAudioEngine), open-source local MLX voice models, and OpenRouter's API (`deepseek/deepseek-v4.1-flash-1214`). It contains **zero proprietary source code, model weights, APIs, branding, logos, icons, or assets** from OpenAI or any other closed-source product.
> - **Trademarks:** Any third-party product or company names referenced in documentation for conceptual context (such as "OpenAI", "Skydive", "macOS", or "Apple") remain the trademarks or property of their respective owners and are used strictly for nominative, educational description.
> - **Autonomous Desktop Control & No Warranty:** This software is provided **"AS IS"**, without warranty of any kind (see [LICENSE](LICENSE)). Because OpenDive can observe your screen and synthesize local mouse/keyboard events when granted macOS permissions, **you use it entirely at your own risk** and are solely responsible for all actions performed on your computer and compliance with any third-party terms of service.

---

## Overview

**OpenDive** is a local-only macOS voice-first desktop assistant prototype exploring real-time screen observation, visual on-screen guidance overlays, and local accessibility/input automation on Apple Silicon.

It uses a two-process local loopback architecture (`127.0.0.1` only):

1. **`app/` — Native Swift / SwiftUI macOS App (`OpenDive.app`)**
   - Menu bar + Dock app with global hotkey (`⌥ + Space`), macOS Keychain API key storage, and onboarding/settings UI.
   - `ScreenCaptureKit` continuous display capture (excluding OpenDive's own windows, with 16:9 viewport framing on ultrawide displays and in-memory redaction for password managers / `AXSecureTextField`).
   - `AXUIElement` interactive accessibility tree extraction across main windows, popovers, and sheets.
   - Magic-tagged `CGEvent` input executor + global `CGEventTap` for instant physical mouse takeover and `Esc` × 2 emergency stop, plus a hard `Guide`-mode input lock.
   - `AVAudioEngine` mic capture and 24 kHz TTS playback with Bluetooth/AirPods echo gating.
   - Click-through transparent `OverlayWindow` for screen annotations, highlights, arrows, callouts, diagrams, and floating control pill + expandable transcript drawer.

2. **`daemon/` — Local Python 3.12+ (`uv`) AI & Voice Daemon (`opendive-daemon`)**
   - Authenticated loopback WebSocket server (`--port 0 --token-stdin`, Bearer token auth, `Origin` rejection, 2 s heartbeat + watchdog).
   - OpenRouter streaming tool-calling harness targeting `deepseek/deepseek-v4.1-flash-1214` with `Normal` / `Fastest` latency profiles, sliding context management, action budgets, focus-loss/stuck recovery, and destructive window-shortcut guards.
   - 100% local Apple Silicon voice pipeline: `silero-vad` (VAD + continuation merging), `mlx-whisper` (`whisper-large-v3-turbo` STT), and `mlx-audio` (`Kokoro-82M` TTS).

---

## Repository Structure

```text
opendive/
├── app/                 # Native macOS SwiftPM app (OpenDiveCore, OpenDiveApp, OpenDiveCoreTests)
├── daemon/              # Local Python 3.12+ uv daemon (WebSocket server, OpenRouter harness, MLX voice)
├── docs/
│   └── IPC_CONTRACT.md  # Frozen v1 local WebSocket JSON & binary frame specification
├── mockups/
│   └── index.html       # Self-contained interactive HTML UI prototype
├── handoffs/            # Engineering handoff & verification logs
├── SPEC.md              # Architecture and technical design specification
├── Makefile             # Root setup, build, test, and run helpers
└── LICENSE              # MIT License
```

---

## Requirements

- **Apple Silicon Mac** (`arm64`) running **macOS 14+**
- **Xcode / Swift toolchain** (`swift build`, `swift test`)
- **Python 3.12+** and **[`uv`](https://docs.astral.sh/uv/)**
- An **[OpenRouter](https://openrouter.ai/) API key** (stored locally in macOS Keychain; never committed to disk)
- macOS permissions granted during onboarding: **Screen Recording**, **Accessibility**, and **Microphone**

---

## Quick Start

```bash
# 1. Install Python daemon dependencies
make setup

# 2. Run all unit tests (daemon pytest + Swift XCTest)
make test

# 3. Build and sign app/build/OpenDive.app
make build-app

# 4. Launch OpenDive.app
make run
```

> **Note on local code signing:** `app/scripts/bundle.sh` automatically signs `OpenDive.app` with a local signing identity if one exists in your Keychain (preserving macOS TCC permission grants across rebuilds), and falls back to ad-hoc signing (`-`) otherwise.

---

## Documentation

- [Technical Specification (`SPEC.md`)](SPEC.md)
- [Loopback IPC Wire Contract (`docs/IPC_CONTRACT.md`)](docs/IPC_CONTRACT.md)
- [Interactive UI Mockup (`mockups/index.html`)](mockups/index.html)

---

## License

Released under the [MIT License](LICENSE). Again, this repository is provided strictly for **educational and research purposes only**, with **no affiliation with OpenAI or any other company**.
