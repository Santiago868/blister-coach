# Blister Coach

A 100% local, pure-**Blood** (`v0.0.19`) macOS guitar tutor that watches your hands via webcam, listens to your acoustic-electric Fender guitar, teaches music fundamentals in structured 30-minute daily sessions, and gets you playing a real song of your choice from Day 1.

## Architecture
- **`pkg/music`** — Open chord grips, Nashville Number System, deterministic Month-1 Capo Arranger (property-tested), ChordPro parser, and 28-day Month-1 curriculum.
- **`pkg/dsp`** — Real-time strum onset detector, lesson-constrained chroma chord classifier, String Roll-Call muted-string checker, and 4-corner fretboard homography.
- **`pkg/coach`** — Wait Mode / Tempo Mode drill engine, 5-stage spaced mastery, local `bsqlite` storage, and optional local LM Studio (`Qwen3.5` MLX) form-check & coaching client.
- **`pkg/mac_av`** — Thin, reusable macOS Objective-C/C hardware shim (`AVFoundation` webcam, `AudioToolbox` CoreAudio live mic/Fender input & speaker output, and ONNX Runtime C bridge) exposed as swappable Blood `service` / `layer` plugs.
- **`pkg/app`** — Native Metal macOS desktop UI built with Blood's `pkg/ui`, `ui.kit`, and `pkg/audio` (`YinDetector` tuner + `<0.2¢` Karplus-Strong `PluckVoice` guitar synth).
- **`docs/blood-shim-notes.md`** — Live engineering field notes documenting everything required to bridge macOS webcam, live CoreAudio, and ONNX Runtime into Blood, written to share back with the Blood community.

## Interactive HTML Guides
Open any of these locally in your browser:
- `plan.html` — Master Plan, Pure Blood Architecture & 28-Day Month-1 Course
- `blood-deep-dive.html` — Complete Blood Language & Compiler Deep-Dive (JS & Rust parallels)
- `blood-audio-guide.html` — Inside Blood's `pkg/audio` + Live Playable Karplus-Strong Synth
- `blood-rebuild-plan.html` — Pure Blood vs. Rust/Rune Tradeoffs & Gains

## Branch & Workflow
All development runs off the `dev` branch via feature branches and pull requests.

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood test
blood check
blood build fretcoach.app.main --dev -o blister-coach
```
