<p align="center">
  <img src="assets/icon-256.png" width="136" height="136" alt="SlimShot Icon">
</p>

<h1 align="center">SlimShot</h1>

<p align="center">
  <strong>88% smaller macOS <code>⌘⇧5</code> screen recordings in ~1 second per 30 seconds - with system audio and FPS control. Background service with (almost) no additional user interface.</strong>
</p>

---

macOS’s built-in **Screenshot.app (`⌘⇧5`)** the easiest way to record your screen on macOS. But it outputs huge, high-bitrate, inefficient QuickTime `.mov` files (~120–150 MB per minute) and cannot record desktop system audio.

**SlimShot** sits invisibly alongside `⌘⇧5` (`0.0%` idle CPU, no Dock icon, no permanent menu-bar icon) and upgrades native screen recordings automatically:

- **Works in the background**: Right after you save your screen recording, SlimShot detects the saved MOV, and begins compressing it and adding system audio. In 0.5-2 seconds, the MP4 is dropped in the same place your screen recording was going, with the original, bloated MOV automatically moved to Trash.
- **Custom transcoder: ~88% Smaller `.mp4` Files in ~1.0–1.6s per 30s of video:** We use a custom encoder that takes advantage of the way macOS encodes screen recordings. It uses 6 parallel zero-copy `VideoToolbox` hardware decode streams + double-ended GOP work-stealing + ARM64 NEON 2×2 Retina downscaling + multi-core `x264` High Profile (`+faststart`)
- **Global System Audio (macOS 14.2+):** Captures 48 kHz stereo desktop audio via CoreAudio Process Tap (`CATapDescription`) and mixes in your microphone track automatically if enabled in `⌘⇧5 → Options`.
- **Discreet Bezel Ear UI:** Only appears while `⌘⇧5` is open. Slides out of the right edge of the physical camera notch on notched MacBooks (or drops down as a subtle top-center bezel tab on un-notched MacBooks & external monitors):
  - Tap **Option (`⌥`)** while `⌘⇧5` is open → toggle **`30` ↔ `60` FPS**
  - Tap **Control (`⌃`)** while `⌘⇧5` is open → toggle **System Audio `ON` ↔ `Muted`**

---

## Install

### Option 1: DMG

Download **`SlimShot-1.0.0.dmg`** from Releases and double-click to install.

The `.dmg` installer will prompt you to move SlimShot to your Applications.

Then, open SlimShot, and it will automatically add itself as a Login Item. You will never have to touch or worry about SlimShot ever again.

### Option 2: Build from Source

Requires macOS 14.0+, Xcode Command Line Tools, and Homebrew `ffmpeg`, `x264`, and `pkg-config`:

```sh
brew install ffmpeg x264 pkg-config
make install
```

---

## Repository Layout

- `src/main.swift` - Zero-polling daemon (`kqueue` + `sysctl` fast-gate), Notch Ear / top-bezel overlay, and CLI.
- `src/engine.c` / `src/engine.h` - In-process C + ARM64 NEON + parallel VideoToolbox + `libx264` transcode & muxer engine.
- `src/sysaudio.m` / `src/sysaudio.h` - CoreAudio global stereo system audio tap (`CATapDescription`) with lock-free SPSC ring buffer and gap-accurate wall-clock sync.
- `scripts/generate_icon.swift` - Vector CoreGraphics generator for `assets/AppIcon.icns`.
- `scripts/bundle_dylibs.py` - Standalone Mach-O framework bundler & `install_name_tool` relocator for `.pkg` distribution.
- `packaging/` - macOS `.pkg` installer scripts (`preinstall`, `postinstall`), `entitlements.plist`, and `Installer.app` UI resources.

See **[PACKAGING.md](PACKAGING.md)** for full Apple Developer ID code-signing and notarization instructions (`make release`).

---

## License

Distributed under the **GNU General Public License v2.0 (or later)** (matching `libx264`). SlimShot is free software.
