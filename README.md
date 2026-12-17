<p align="center">
  <img src="resources/icon-256.png" width="128" height="128" alt="Skygate App Icon" />
</p>

<h1 align="center">Skygate</h1>

<p align="center">
  <strong>Stop paying for silence in OpenAI Skydive.</strong><br/>
  A free, native macOS menu-bar app that wakes Skydive the instant you speak — without cutting off your first words — and automatically stops it the moment your task is done.
</p>

<p align="center">
  <a href="https://github.com/initiator1/skygate/releases/latest"><strong>Download Signed &amp; Notarized DMG (macOS)</strong></a> ·
  <a href="#how-it-works-plain-english">How It Works</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="https://douglasbaker.net">Built by Douglas Baker</a>
</p>

<p align="center">
  <img src="resources/demo.gif" width="840" alt="Skygate live demo: hands-free voice wake, Skydive execution, and automatic stop back to $0 idle" />
  <br/>
  <sub><em>Hands-free wake from $0 idle → Skydive scrolls to Quick Start &amp; copies the Homebrew command → Skygate counts down &amp; auto-stops back to $0.</em></sub>
</p>

> **Unofficial Utility:** Skygate is an independent, open-source macOS utility and is **not affiliated with, endorsed by, or sponsored by OpenAI**. "OpenAI", "ChatGPT", and "Skydive" are trademarks of their respective owners and are used solely to describe compatibility.

> **Privacy &amp; No Liability:** In default **Any Speech** mode, Skygate wakes Skydive whenever it hears speech in your room — **use Any Speech mode in quiet, private, single-user environments only** (or switch to **Wake Mode → Wake Word Only (`"Skydive"`)** for shared or noisier rooms!). Always pause Skygate (`⌃⌥⇧G`) or lock your Mac when stepping away. Provided **"AS IS"** under the [MIT License](LICENSE) with no warranty or liability for actions performed on your machine.

---

## Why Skygate Exists

OpenAI’s **Skydive** streams live 30 FPS video of your screen and live audio from your microphone the entire time it’s active. Even when you aren’t talking — while you’re reading, thinking, or scrolling — **that silent listening time counts against your shared ChatGPT Pro / Business usage allowance** (and burns workspace credits by the second).

Without Skygate, you either burn through hours of quota in silence, or you have to remember to manually click **Speak** and **Stop** after every single request.

**Skygate acts like a motion-sensor light switch for Skydive:** it runs locally on your Mac at **$0 usage cost**, turns Skydive on automatically the moment you start talking, and turns it right back off a few seconds after your request finishes.

---

## How It Works (Plain English)

1. **Zero-cost local listening:** While idle, Skygate listens to your microphone locally inside your Mac’s memory using a tiny speech-frequency detector. Nothing is sent over the internet, nothing is recorded to disk, and Skydive stays completely stopped at **0 FPS / $0 usage**.
2. **Instant wake + "time-machine" audio buffer (optional with BlackHole):** Normally, Skydive takes ~1.5 seconds to wake up and start listening — which would clip the first words of your sentence. When you install the free [BlackHole 2ch](https://existential.audio/blackhole/) virtual audio driver, Skygate keeps a rolling 6-second loop strictly in RAM (like a dashcam loop that constantly overwrites itself). The millisecond Skydive finishes waking up, Skygate hands it the start of your sentence from 450ms *before* you began speaking, then smoothly catches up to live audio during your first brief pause.
3. **Automatic stop when done:** Skygate watches Skydive’s real-time task state on your Mac. Once Skydive finishes carrying out your request (or finishes speaking back to you), Skygate counts down a short grace window (default **3.5 seconds** — just keep talking if you have a follow-up!) and then clicks Skydive’s **Stop Skydive** button cleanly, dropping usage right back to zero. It also includes an automatic safety timeout if Skydive ever gets stuck in `"Working"`.

```
[Skygate Armed ($0)]
        │  Local voice detector hears you start speaking (~160ms)
        ▼
[Waking Skydive]      ──▶ Rewinds 450ms in RAM loop so your first words aren't clipped
        │  Skydive connects (~1.2–1.6s)
        ▼
[Live / Working]      ──▶ Replays buffered first words, catches up cleanly to live audio
        │  Skydive finishes your task (or idle safety timeout fires)
        ▼
[Stop in 3s…]         ──▶ Speak to keep going; stay quiet to auto-stop
        │
        ▼
[Skygate Armed ($0)]  (Skydive back in standby, 0 FPS, mic restored)
```

---

## Quick Start

### 1. Download & Install

**Option A — Tell Your AI Agent (Fastest):**
Paste this into Codex, Claude Code, Cursor, or any Mac coding agent:

```text
Install Skygate on my Mac from https://github.com/initiator1/skygate
(including optional BlackHole 2ch for zero-clip pre-roll), launch it,
and walk me through granting Microphone + Accessibility permissions
and running the 4-second Auto-Calibrate.
```

**Option B — Homebrew Cask (One Command, Apple-Notarized):**

```zsh
brew install --cask initiator1/tap/skygate
```

**Option C — Direct DMG Download:**
1. Download **`Skygate-0.2.0.dmg`** from [GitHub Releases](https://github.com/initiator1/skygate/releases/latest).
2. Drag **Skygate** into **Applications** and open it.

**Option D — Build from Source** *(requires Xcode Command Line Tools + Homebrew)*:

```zsh
brew install portaudio
git clone https://github.com/initiator1/skygate.git
cd skygate
./scripts/install.sh
```

*(Optional, strongly recommended for **Zero-Clip Pre-Roll** so your first syllables are never cut off during Skydive's startup:)*

```zsh
brew install blackhole-2ch
```

*(Reboot or restart CoreAudio once after installing BlackHole. Skygate detects it automatically — keep your regular microphone selected in macOS Sound Settings.)*

### 2. Grant Two macOS Permissions

1. **Microphone** — Click **Allow** when macOS prompts on first launch so Skygate can detect your voice locally in RAM.
2. **Accessibility** — Click **Skygate** in your menu bar → **`⚠️ Grant Accessibility Permission…`**, toggle **Skygate** ON in System Settings, then click **Restart Skygate** in the menu bar. This lets Skygate click **Speak to Skydive** and **Stop Skydive** cleanly without sending stray keys to your other apps.

### 3. Run the 4-Second Auto-Calibrate *(Strongly Recommended!)*

Every microphone and room has a completely different background noise level (a MacBook built-in mic, AirPods, and a studio XLR mic can differ by 30+ dB).

1. Click **Skygate** in your menu bar → **Voice Wake Sensitivity → Tune & Auto-Calibrate (Live Meter)…**
2. Click **`Auto-Calibrate (4s)`**: stay quiet for 2 seconds while it measures your room, then speak a normal phrase for 2 seconds.
3. Done! Skygate automatically sets the exact trigger threshold for your mic and room (and you can fine-tune the sliders anytime while watching the live meter).

---

## Key Features

* **Two Wake Modes: Quiet-Room VAD or Local On-Device Wake Word (`v0.2`)** — Choose instant **Any Speech** wake in private quiet rooms, or enable **Wake Word Only** (*`"Skydive"`*, *`"Hey Skydive"`*, *`"Computer"`*, or any custom phrase) powered by Apple’s 100% on-device `SFSpeechRecognizer` (zero external model downloads, 0% speech CPU during silence, feeds straight into the same 6-second pre-roll ring buffer).
* **Custom Skydive Hotkey Recorder** — Pick a preset (`Ctrl + Space`, `Ctrl + Option + Space`, etc.) or click **Record Custom Hotkey…** to bind any arbitrary modifier + key combo if OpenAI or your Mac setup uses a custom shortcut.
* **Works with any Mac microphone** — MacBook built-in mic, AirPods / Bluetooth headsets (with automatic sample-rate conversion), USB mics, and multi-channel audio interfaces (automatically caps 4-channel interfaces like Focusrite Scarlett 2i2 to inputs 1–2 so loopback channels are never captured).
* **4-Second Auto-Calibrator & Live dBFS Meter** — Automatically tunes wake sensitivity to your exact microphone and room, plus manual minimum-level (`-65` to `-20 dBFS`) and room-noise margin (`+6` to `+24 dB`) sliders.
* **Zero-Clip Pre-Roll (Automatic with `BlackHole 2ch`)** — Replays from 450ms before speech onset and smoothly crossfade-skips silence gaps to catch up to live audio. Works in Direct Mode with zero extra drivers if BlackHole isn’t installed.
* **Universal Call & Dictation Guard** — Automatically pauses waking whenever **any other app** (Zoom, FaceTime, Discord, Slack, Meet, Teams, LipTyper, Superwhisper, Wispr Flow, etc.) is actively using your microphone, plus a configurable hold-to-suppress key (Right Option by default).
* **Global Pause Hotkey (`⌃⌥⇧G`) & Launch at Login** — Instantly pause/resume from any app (closing local mic capture completely), and optionally start Skygate automatically at login.
* **Native & Tiny** — Pure Objective-C / CoreAudio / PortAudio binary (<1% CPU, zero Electron, zero Python runtime).

---

## Privacy & Technical Boundaries

* **100% local, zero network, zero disk audio:** Skygate makes zero network connections, collects zero telemetry, and never saves audio to disk. The rolling 6-second pre-roll buffer exists strictly in RAM.
* **No patching, no auth access, no limit bypassing:** Skygate never reads OpenAI credentials, API traffic, or screen contents. It only watches macOS ScreenCaptureKit / Skydive timing events and clicks the exact same **Speak to Skydive** / **Stop Skydive** controls you click by hand. If OpenAI displays a 50% usage confirmation prompt, Skygate backs off safely and leaves it to you.
* **Crash-safe mic restoration:** When using BlackHole 2ch pre-roll, Skygate saves your original microphone’s CoreAudio UID before switching and restores it on stop, sleep, quit, `SIGTERM`, or crash recovery.

---

## Menu Bar States

| Indicator | Meaning |
| --- | --- |
| `waveform` **Skygate** | Armed locally at **$0 Skydive usage** |
| `mic.fill` **Waking…** | Speech detected; buffering pre-roll & waking Skydive |
| `waveform.circle.fill` **Live** | Skydive mic + screen stream active |
| `gearshape.fill` **Working** | Skydive actively executing actions |
| `timer` **Stop 3s** | Task complete — speak to keep alive, or stay quiet to auto-stop |
| `pause.circle` **Paused** | Paused (`⌃⌥⇧G`); local mic completely closed |

---

## Troubleshooting

* **Accessibility looks ON in System Settings, but Skygate still shows a warning:** After updating or rebuilding with ad-hoc signing, macOS TCC can keep a stale entry. Click **`⚠️ Grant Accessibility Permission…` → `Reset Stale Entry & Re-Prompt`**, re-enable **Skygate**, and click **Restart Skygate**.
* **Too sensitive or not sensitive enough:** Open **Voice Wake Sensitivity → Tune & Auto-Calibrate (Live Meter)…** and run the 4-second Auto-Calibrator.
* **Permissions reset after rebuilding from source:** Sign with a local Apple Development or Developer ID certificate (`CODESIGN_IDENTITY="Apple Development: Your Name" ./scripts/install.sh`) so macOS preserves trust across rebuilds.
* **Skydive UI changed after an OpenAI update:** Click **Advanced & Diagnostics → Dump Skydive UI Tree (AX)** and open a GitHub issue with the output.

---

## About the Author

Built by **Douglas Baker** — building practical AI tools, native macOS utilities, and agentic workflows.
More projects & AI work at **[douglasbaker.net](https://douglasbaker.net)**.

## License

MIT — see [LICENSE](LICENSE).
