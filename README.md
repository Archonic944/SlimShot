<p align="center">
  <img src="assets/icon-256.png" width="136" height="136" alt="SlimShot Icon">
</p>

<h1 align="center">SlimShot</h1>

<p align="center">
  <strong>88% smaller macOS <code>⌘⇧5</code> screen recordings in ~1 second — with OBS-style System Audio and zero menu-bar clutter.</strong>
</p>

---

macOS’s built-in **Screenshot.app (`⌘⇧5`)** is effortless to invoke, silent, and native—but it outputs huge, inefficient QuickTime `.mov` files (~120–150 MB per minute) and cannot record desktop system audio.

**SlimShot** sits invisibly alongside `⌘⇧5` (`0.0%` idle CPU, no Dock icon, no permanent menu-bar icon) and upgrades native screen recordings automatically:

- **~88% Smaller `.mp4` Files in ~1.0–1.6s per 30s:** Uses 6 parallel zero-copy `VideoToolbox` hardware decode streams + double-ended GOP work-stealing + ARM64 NEON 2×2 Retina downscaling + multi-core `x264` High Profile (`+faststart`), replacing the `.mov` in your save folder with a universally playable `.mp4` (Discord, GitHub, Slack, browsers) and moving the bloated original to Trash.
- **OBS-Style Global System Audio (macOS 14.2+):** Captures crystal-clear 48 kHz stereo desktop audio via CoreAudio Process Tap (`CATapDescription`) with sub-millisecond wall-clock lip-sync—and mixes in your microphone track automatically if enabled in `⌘⇧5 → Options`.
- **Discreet Bezel Ear UI:** Only appears while `⌘⇧5` is open. Slides out of the right edge of the physical camera notch on notched MacBooks (or drops down as a subtle top-center bezel tab on un-notched MacBooks & external monitors):
  - Tap **Option (`⌥`)** while `⌘⇧5` is open → toggle **`30` ↔ `60` FPS**
  - Tap **Control (`⌃`)** while `⌘⇧5` is open → toggle **System Audio `ON` ↔ `Muted`**

---

## Install

### Option 1: Installer Package (`.pkg`)

Download **`SlimShot-1.0.0.pkg`** from Releases and double-click to install.

Because SlimShot has no Dock window or menu-bar icon, the `.pkg` installer handles everything in two clicks:
1. Installs self-contained `/Applications/SlimShot.app` (all `FFmpeg` + `x264` libraries bundled inside).
2. Installs the `slimshot` CLI to `/usr/local/bin/slimshot`.
3. Registers and starts the background LaunchAgent immediately—just press `⌘⇧5`.

### Option 2: Build from Source

Requires macOS 14.0+, Xcode Command Line Tools, and Homebrew `ffmpeg`, `x264`, and `pkg-config`:

```sh
brew install ffmpeg x264 pkg-config
make install
```

---

## CLI Usage

```text
slimshot                   Show current mode, status, and last compression summary
slimshot 30 | 60 | toggle  Set or toggle FPS mode (30 or 60)
slimshot audio [on|off]    Toggle or set system audio capture
slimshot on | off          Enable or pause automatic compression
slimshot <file.mov>        Compress any video file to .mp4 manually (keeps original)
slimshot restart           Restart the background LaunchAgent
slimshot uninstall         Stop the agent and cleanly remove SlimShot
```

---

## Repository Layout

- `src/main.swift` — Zero-polling daemon (`kqueue` + `sysctl` fast-gate), Notch Ear / top-bezel overlay, and CLI.
- `src/engine.c` / `src/engine.h` — In-process C + ARM64 NEON + parallel VideoToolbox + `libx264` transcode & muxer engine.
- `src/sysaudio.m` / `src/sysaudio.h` — CoreAudio global stereo system audio tap (`CATapDescription`) with lock-free SPSC ring buffer and gap-accurate wall-clock sync.
- `scripts/generate_icon.swift` — Vector CoreGraphics generator for `assets/AppIcon.icns`.
- `scripts/bundle_dylibs.py` — Standalone Mach-O framework bundler & `install_name_tool` relocator for `.pkg` distribution.
- `packaging/` — macOS `.pkg` installer scripts (`preinstall`, `postinstall`), `entitlements.plist`, and `Installer.app` UI resources.

See **[PACKAGING.md](PACKAGING.md)** for full Apple Developer ID code-signing and notarization instructions (`make release`).

---

## License

Distributed under the **GNU General Public License v2.0 (or later)** ([LICENSE](LICENSE)), matching `libx264`.
