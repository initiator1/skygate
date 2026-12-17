<p align="center">
  <img src="resources/icon-256.png" width="128" height="128" alt="Skygate App Icon" />
</p>

<h1 align="center">Skygate</h1>

<p align="center">
  <strong>A lightweight, zero-cost local voice gate &amp; auto-stopper for OpenAI Skydive on macOS.</strong>
</p>

> **Unofficial Utility:** Skygate is an independent, open-source macOS utility and is **not affiliated with, endorsed by, or sponsored by OpenAI**. "OpenAI", "ChatGPT", and "Skydive" are trademarks of their respective owners and are used solely to describe compatibility.

> **Quiet, Private Environments Recommended &amp; No Liability:** Skygate uses local voice-activity detection (VAD) rather than a wake word, so it **works best in quiet, private, single-user rooms** (background TV, noisy cafes, or shared offices will cause false wakes — and anyone within earshot of your microphone could wake Skydive on an unlocked Mac). Because every microphone and room has a different noise floor, use **Voice Wake Sensitivity → Tune &amp; Auto-Calibrate…** (a 4-second live dBFS calibrator) to dial Skygate in for your exact setup, and pause Skygate (`⌃⌥⇧G`) or lock your Mac whenever you step away. Provided **"AS IS"** under the [MIT License](LICENSE) with no warranty or liability for actions performed on your machine.

OpenAI’s **Skydive** streams live 30 FPS desktop video and live microphone audio continuously while active — meaning silent background listening counts directly against your shared ChatGPT Pro / Business usage allowance (and burns workspace credits by the second).

**Skygate** sits quietly in your macOS menu bar at **$0 usage cost**, listens locally in RAM for your voice, wakes Skydive the moment you start speaking, replays your first words so nothing gets clipped during Skydive’s ~1.5s startup, and automatically clicks **Stop Skydive** a few seconds after Skydive finishes your task.

```
[🟢 Skygate Armed ($0)]
        │  Local speech-band VAD detects your voice (~160ms)
        ▼
[🎙️ Waking Skydive]  ──▶ Rewinds 450ms in RAM ring buffer (Zero-Clip Pre-Roll)
        │  Skydive mic stream connects (~1.2–1.6s)
        ▼
[🔵 Live / ⚙️ Working] ──▶ Replays buffered first words, catches up cleanly to live audio
        │  Skydive finishes task (or idle safety timeout fires)
        ▼
[⏳ Stop 3s]          ──▶ Speak to cancel & keep going; stay quiet to auto-stop
        │
        ▼
[🟢 Skygate Armed ($0)] (Skydive back in standby, 0 FPS, mic released)
```

---

## Key Features

* **Works out of the box with any Mac microphone** — MacBook built-in mic, AirPods / Bluetooth headsets (with automatic sample-rate conversion), USB microphones, and multi-channel audio interfaces (caps 4ch interfaces like Focusrite Scarlett 2i2 to ch 1–2 so loopback channels are never captured).
* **Optional Zero-Clip Pre-Roll (with `BlackHole 2ch`)** — Automatically detects if `BlackHole 2ch` is installed and buffers up to 6 seconds of audio strictly in RAM, replaying from 450ms *before* voice onset and crossfade-skipping silence gaps so Skydive hears syllable #1 despite its ~1.5s warm-up time. Without BlackHole, Skygate still runs full local voice-wake + auto-stop in Direct Mode.
* **Action-Aware Auto-Stop + Stuck-Session Safety Net** — Watches Skydive’s task-completion events, spoken audio output, and live Accessibility state so it auto-stops cleanly after your task finishes (default `3.5s` grace window, cancelable simply by speaking again) *and* catches stuck `"Working"` sessions automatically (`8s` idle fallback).
* **Live dBFS Calibration & Custom Sensitivity Sliders** — Because built-in MacBook mics, AirPods, and studio XLR interfaces have wildly different noise floors, Skygate includes a native **Live dBFS Meter + 4-second Auto-Calibrate** panel (`Voice Wake Sensitivity → Tune & Auto-Calibrate…`) with customizable minimum trigger level (`-65` to `-20 dBFS`) and noise-floor margin (`+6` to `+24 dB`).
* **Universal Call & Dictation Coexistence Guard** — Automatically suppresses waking whenever **any other app** (Zoom, FaceTime, Discord, Slack, Meet, LipTyper, Superwhisper, Wispr Flow, etc.) is actively using your microphone, plus an optional hold-to-suppress key (e.g., Right Option for push-to-talk dictation).
* **Global Pause Hotkey (`⌃⌥⇧G`)** — Instantly pause or resume Skygate from any app, closing local mic capture completely.
* **Native & Lightweight** — Pure Objective-C / CoreAudio / PortAudio macOS menu-bar app (~200 KB binary, <1% CPU, zero Electron/Python runtime).

---

## Quick Start

### 1. Install Skygate

**Option A — Prebuilt App (Recommended):**
Download `Skygate-0.1.0.dmg` from [GitHub Releases](https://github.com/initiator1/skygate/releases), drag **Skygate** to **Applications**, and open it.

**Option B — Build from Source** *(requires Xcode Command Line Tools + Homebrew)*:

```zsh
brew install portaudio
git clone https://github.com/initiator1/skygate.git
cd skygate
./scripts/install.sh
```

*(Optional — for **Zero-Clip Pre-Roll** so your first words are never cut off during Skydive's startup:)*

```zsh
brew install blackhole-2ch
```

*(Then reboot or restart CoreAudio once so macOS sees `BlackHole 2ch`. Skygate detects it automatically — leave your normal mic selected in macOS Sound Settings.)*

### 2. Grant Two macOS Permissions

1. **Microphone** — macOS prompts on first launch so Skygate can run local voice-activity detection in RAM.
2. **Accessibility** — Click **Skygate** in your menu bar → **`⚠️ Grant Accessibility Permission…`** so Skygate can press Skydive’s **`Speak to Skydive`** and **`Stop Skydive`** buttons cleanly without sending stray keystrokes to your active apps. *(Restart Skygate once after toggling Accessibility on.)*

### 3. Just Talk

Leave Skydive in standby (or hidden — configure your **Skydive Launch Hotkey** in Skygate’s menu if you changed it from OpenAI’s default `Ctrl + Space`). Start speaking normally in a quiet room, watch Skydive execute your command, and watch Skygate drop it right back to `$0` standby a few seconds later.

---

## Privacy & Safety Boundaries

* **100% local, zero network, zero disk audio:** Skygate makes no network connections and never writes audio to disk. The rolling 6-second pre-roll buffer lives strictly in RAM and is overwritten continuously.
* **No patching, no auth access, no limit bypassing:** Skygate never inspects OpenAI credentials, API traffic, or screen content. It only reads macOS ScreenCaptureKit / Skydive timing state and clicks the exact same **Speak to Skydive** / **Stop Skydive** buttons you click manually. If OpenAI displays a 50% usage confirmation prompt, Skygate safely backs off and leaves it to you.
* **Crash-safe mic restoration:** If you use BlackHole 2ch pre-roll, Skygate saves your original mic’s CoreAudio UID before switching and restores it on stop, sleep, quit, `SIGTERM`, or crash recovery.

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

* **Accessibility looks ON in System Settings, but Skygate still shows a warning:** After updating or rebuilding with ad-hoc signing, macOS TCC can keep a stale entry. Click **`⚠️ Grant Accessibility Permission…` → `Reset Stale Entry & Re-Prompt`** (or select **Skygate** in System Settings → Privacy & Security → Accessibility, click **`−`** to remove it, re-add it, and click **Restart Skygate**).
* **Permissions reset after rebuilding from source:** Sign with a local Apple Development or Developer ID certificate (`CODESIGN_IDENTITY="Apple Development: Your Name" ./scripts/install.sh`) so macOS preserves Accessibility & Microphone trust across builds.
* **False wakes in a noisy room:** Switch **Voice Wake Sensitivity** to **Strict (`+18 dB / -38 dBFS`)** or toggle **Suppress Wake During System Audio**.
* **Mic too quiet to wake:** Switch **Voice Wake Sensitivity** to **Quiet Room (`+10 dB / -52 dBFS`)** and check the live dBFS / room-floor readout in the menu.
* **Skydive UI changed after an OpenAI update:** Click **Advanced & Diagnostics → Dump Skydive UI Tree (AX)** and file an issue with the output.

---

## License

MIT — see [LICENSE](LICENSE).
