# Walt (this fork)

Hands-free "Hey Walt" on Ray-Ban Meta glasses, answering from an Obsidian vault.

## What changed from upstream VisionClaude

- **Meta SDK 1.1.0.** Glasses camera ported to the DAT 1.x lifecycle:
  `createSession` → `session.start()` → `addCamera` → `camera.stream.start()`.
  Package URL moved to `github.com/meta/meta-wearables-dat-ios`; iOS 17.2 minimum (SDK requirement).
- **"Hey Walt" wake word.** On-device speech keeps listening, but nothing goes to Claude
  until the utterance starts with "Walt" or "hey/ok Walt". "Hey Walt" alone answers "Yeah?".
  After a reply, follow-ups work without the wake word for 20 s (`wakeWordWindow`).
  Listening restarts itself if recognition dies. Matcher: `Services/WakeWord.swift`.
- **Locked-down Claude session** (`walt.sh`): vault read tools + inbox-only writes + reply,
  plus Read of the glasses frame folder only. No shell, no edits, no web; everything else auto-denied.
- **Security fixes in the channel server:**
  - `/token` trusted the `Host` header, so any device on the Wi-Fi could fetch the token
    with `Host: localhost`. Now it checks the socket address.
  - `/files/` (spoken reply audio) was served before the auth check, with guessable
    timestamp names. Now it needs the token; the app sends it.

## Run it

1. Mac: `./walt.sh` (needs `bun`, `uv`, `claude`). Test without glasses: `./walt.sh --check "what's due this week?"`
2. Get the token: `curl -s localhost:18790/token`
3. Phone app → Settings: host = your Mac's `.local` name, port 18790, paste the token.
4. Frame source → Ray-Ban, then say "Hey Walt, ...".

## Before the app can build

- Xcode (full app, not just Command Line Tools).
- Developer Mode (your own glasses): `MetaAppID` is `0` and `ClientToken` empty, already set. For a release channel, put in `MetaAppID` and `ClientToken`
  with your own app's values from the Wearables Developer Center (the ones there are upstream's).
- Set `DEVELOPMENT_TEAM` to your Apple team.
- Meta AI app: enable Developer Mode for the glasses.
