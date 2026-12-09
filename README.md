# SakuVision

A voice assistant for Meta Ray-Ban glasses, backed by a Claude Code session running on a
home server.

Double-tap the glasses (or say "Hey Claude" in wake-word mode), ask about what you are looking at
or about anything else, and the answer is spoken back through the glasses as it streams in.

- `ios/`: the iPhone app (SwiftUI, Meta Wearables Device Access Toolkit 1.1.1, on-device speech
  recognition, streamed text-to-speech). Built by `.github/workflows/ios.yml` on GitHub's macOS
  runners; the unsigned `SakuVision.ipa` is published as the `latest` release.
- `server/`: the bridge that runs on the home server: one WebSocket per phone, a long-lived
  headless Claude Code process, sentence streaming, barge-in.
- `docs/PROTOCOL.md`: the WebSocket protocol between the two.

No secrets live in this repository. The server token is generated on the server and typed into the
app once.

## Credits

Parts of the design (an iOS app bridging glasses camera and voice into a Claude Code session) come
from [VisionClaude](https://github.com/mrdulasolutions/visionclaude) by MR Dula Solutions,
MIT License. SakuVision is a rewrite against DAT 1.1.1; see `LICENSE`.

The Meta Wearables Device Access Toolkit is used under the
[Meta Wearables Developer Terms](https://wearables.developer.meta.com/terms) and is not
redistributed here (it is fetched by Swift Package Manager at build time).

Not affiliated with Meta or Anthropic.
