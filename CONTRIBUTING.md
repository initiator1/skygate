# Contributing to Skygate

Pull requests and issue reports are very welcome!

## Local Development

```zsh
brew install portaudio
./scripts/build.sh
open build/Skygate.app
```

To keep macOS Accessibility & Microphone permissions intact across rebuilds, sign with your local Apple Development certificate:

```zsh
CODESIGN_IDENTITY="Apple Development: Your Name" ./scripts/build.sh
```

## Debugging Skydive UI Changes

If an OpenAI Skydive update changes button labels or window structure:
1. Click **Skygate → Advanced & Diagnostics → Dump Skydive UI Tree (AX)** while Skydive is in standby and while it is live.
2. Open an issue with the anonymized AX tree and macOS / Skydive version numbers.

## Design Boundaries

- **100% local, zero telemetry:** Audio must stay strictly in RAM; never write audio to disk or send anything over the network.
- **Standard OS interfaces only:** Skygate automates normal user interactions via macOS Accessibility, CoreAudio, and unified logs — never binary patching, memory injection, or bypassing OpenAI prompts/limits.
