# SakuVision wire protocol (v1)

One WebSocket between the iPhone app and the server on docker-host.

- URL: `ws://<host>:18790/ws` — host is docker-host's Tailscale IP `100.77.187.77`
  (or MagicDNS `docker-host`). The server binds to the Tailscale IP and localhost only.
- Auth: header `Authorization: Bearer <token>` (preferred) or `?token=<token>`.
  Token is 64 hex chars, entered once in the app's Settings (or scanned as a QR).
- All frames are JSON text messages. Every message has `"t"` (type).
- Health (no auth, no secrets): `GET /health` → `{"ok":true,...}`.

## Client → server

| t | fields | meaning |
|---|---|---|
| `hello` | `app` (version), `build`, `device`, `profileExpires` (ISO-8601 or null) | first message after connect |
| `frame` | `jpeg` (base64), `src` (`glasses`, `photo` = glasses still, `phone`, `phone-photo`), `w`, `h` | newest camera frame. Server keeps only the latest one, in memory. Send at wake time (and while listening, at most 1/s). |
| `ask` | `id` (uuid), `text`, `useFrame` (bool), `voice` {`engine`,`voice`,`speed`} or null, `mode` (expert mode id) | a finished utterance. If `useFrame` and the latest frame is < 15 s old, it is attached as an image. The mode's instructions (server/modes.json) and an iPhone-camera note are prefixed to the text. |
| `cancel` | `id` | user barged in / tapped stop. Server interrupts the running answer. |
| `state` | `glasses` {`connected`,`registered`,`battery`,`streaming`,`thermal`}, `app` {`listening`,`mode` (`wake`/`tap`), `keepRunning` (background mode on), `background` (app closed or phone locked), `phase`, `camera`, ...} | telemetry, send on change and every 60 s. Used for alerts. |
| `ping` | — | keepalive every 20 s. |
| `modes` | — | asks for the expert mode list again (also sent in `ready`). |

## Server → client

| t | fields | meaning |
|---|---|---|
| `ready` | `session`, `model`, `modes` [{`id`,`name`,`prompt`,`quick`[]}] | handshake reply. |
| `announce` | `id`, `text`, `audio`?/`fmt` | text typed on the PC dashboard: speak it now (interrupts). |
| `remoteAsk` | `id`, `text` | a question typed on the PC dashboard; its `say`/`done` follow with this `id`. |
| `say` | `id`, `seq`, `text` | one sentence, plain text, ready for TTS. `seq` starts at 0. Speak in `seq` order as they arrive (stream, don't wait for `done`). |
| `delta` | `id`, `text` | raw streamed text, for the on-screen transcript only. |
| `working` | `id`, `what` | Claude started a tool (e.g. "Checking Plex"). App may show a spinner / soft earcon. |
| `done` | `id`, `text` (full answer), `ms` (server time ask→done), `firstMs` (ask→first `say`) | answer finished. |
| `error` | `id` (may be null), `text` | speakable error ("I hit the usage limit, it resets at 3 PM"). |
| `pong` | — | keepalive reply. |

## Rules
- One answer at a time. A new `ask` while one is running = implicit `cancel` of the old one.
- `say` text never contains markdown, emoji, URLs or code; the server strips them.
- If the socket drops, the app reconnects forever with backoff (1, 2, 4 … max 15 s) and on
  network change / app foreground. Never give up.
- The app must never wait forever for an answer: if no `say`/`working` within 20 s of `ask`,
  it speaks "No answer from the server" and returns to idle.

## PC dashboard
`GET /dash?token=<token>` (same token, same Tailscale/localhost limit) sets an HttpOnly cookie and
redirects to `/dash`. `/dash/ws` streams status + the activity log (asks, answers, tools, pictures,
app log, connections; last 400 in memory) and accepts `{"t":"speak"|"ask","text":...}`.
`/dash/pic` is the newest picture the app sent.


## Camera: Claude looks only when it decides to (Dec 10 2026)
- `ask` no longer attaches a picture. The server keeps the newest `frame` in memory (15 s) and Claude
  gets it only by calling the MCP tool `look` (`server/camera_mcp.py`, registered with `--mcp-config`,
  allowed in `voice-settings.json`). The tool calls `GET /internal/look?sharp=0|1` (127.0.0.1 + token).
- Server -> phone (build 15+): `takePhoto` (sharp=1: take a still photo, upload it as `frame` src `photo`)
  and `grabFrame` (no fresh frame on the server: upload the newest video frame). Older builds ignore them;
  the server then uses the frame they upload with every question.
- The app no longer takes photos from phrases in his speech (`wantsPhoto` is unused); quick-question
  buttons still take a photo.

## Voice Claude setup (Dec 10 2026)
- Model: `opus` alias by default (newest Opus); `switch_model` MCP tool -> `POST /internal/model` -> stream-json
  `control_request` `set_model` (in place, same conversation); choice kept in `STATE/model.json`.
- One conversation for good: no nightly fresh session. Past `COMPACT_TOKENS` and idle `COMPACT_IDLE_S`, the
  server sends `/compact`. Permission mode `bypassPermissions`; `voice-settings.json` keeps a hard-deny list.
- Delete guard: PreToolUse hook `server/delete_guard.py` blocks deleting/destroying commands and MCP tools unless
  `GET /internal/confirm` says the current question is his yes (`is_yes`) to a previous answer that asked something.
- Pronunciation: `server/pronounce.json` (+ git-ignored `pronounce.local.json`) rewrites words/units before TTS only.
- Phonon expression (Dec 10 2026): no emotion/SSML/tags/cloning/CFG in ptts 0.8.4. Worker maps speed to the
  `duration_delta` condition (no pitch shift), renders "..." as a hesitation pause and a dash as a short beat
  (the library's normalizer would drop both). Server: "..." no longer ends a sentence; `[slow]`/`[fast]` at a
  sentence start = pace for that sentence (stripped from display and speech).
- Fillers (uh, um, erm, hmm; "er" is read as "uh"): the Phonon worker synthesizes each alone and reshapes it
  with Praat (praat-parselmouth in venv-phonon): -2 st, flattened, stretched to 0.40-0.52 s, 40 ms after the
  phrase before, 150 ms (or 0.42 s after "...") before the rest. "uh huh" / "mm-hmm" are left alone.

## App build 17 (Dec 10 2026)
- End of turn: Smart Turn v3.2 CoreML (BSD-2, aufklarer/Smart-Turn-v3.2-CoreML @75f0697, fetched + sha256-checked by
  CI into ios/Models, not in git). After a pause (>=0.55 s): p>=0.85 -> done; p>=0.5 and pause>=silenceSeconds -> done;
  else wait (recheck 0.35 s) up to maxWait 2.5 s (3.0 s after unfinished words). The model gets the turn only up to
  0.2 s after the last loud sound (long silence biases it to "done", measured). Loudness check: still making sound
  -> wait; hard limit counted from the last recognised word (noise can't stall it).
- Listening chime (Chime.swift) through the session, on tap and the moment the wake word is heard.
- Audio profiles: listen = playAndRecord/voiceChat/HFP (glasses mic, call quality, no ducking); speak =
  playAndRecord/default/A2DP (hi-fi, iPhone mic for barge-in, others ducked). Switch before the first sentence
  (waits <=2 s for A2DP), back on any non-speaking phase. If the mic cannot restart while locked within 8 s of a
  switch, switching is disabled in the background for that run. Setting "Hi-fi voice in the glasses" (default on).

## Delivery and resume (build 21)

- Phone -> server `ask` now also carries `age` (seconds since he said it) and `have` (highest answer
  `seq` the phone already has, -1 if none). The server answers `{"t":"ack","id"}` at once, before any work.
  The phone keeps the question queued (bubble "Waiting to send") until that receipt arrives; without one in
  3 s it reconnects and resends with the SAME id. Several undelivered questions are joined into one new id
  (the old id is cancelled).
- The server remembers question ids for 15 min (max 40): an `ask` with a known id is never sent to Claude
  again; the server only replays the parts the phone is missing.
- `{"t":"resume","id","have"}` after a reconnect mid-answer: the server replays recorded `say` messages
  with `seq > have`, then `done`/`error`. The phone ignores `say` seqs it already has.
- `age >= 15` s: Claude gets "(Sent N seconds late...)"; `age >= 120` s: "(Brandon said this about N
  minutes ago... check he still wants it)".
- Dead link: phone pings every 5 s and drops the link after 12 s with no message; server heartbeat 10 s.
- Log lines made while offline are queued on the phone (max 400) and sent after reconnecting,
  prefixed "[offline HH:MM:SS UTC]".

## Speech handling (build 21)

- The iPhone recognizer restarts after a ~1.5-2 s pause and drops the earlier words. While he talks to
  Claude, SpeechListener keeps them (`committed`) and logs "recognizer restarted after a pause; kept ...".
- Word log (only while he talks to Claude, never idle wake-word chatter): `words + "..."` (new words),
  `words ~ "..."` (recognizer changed earlier words), `heard (<reason>): "<full text>"`.
- While Claude speaks, only "Hey Claude"/"OK Claude" (whole words, still there after 0.35 s, not while the
  sentence playing says "Claude") or a tap interrupts. The question is the text after the last such phrase;
  the iPhone mic stays on until he finishes it.
- CI: a commit message with `[hold]` publishes the "pending" pre-release (not installed by atvloadly).
  To install: promote it to the "latest" release, then trigger atvloadly.
