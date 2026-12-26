# Sottovoce

(Formerly "Transcribe" — renamed 2026-08-01; bundle id `com.samirettali.sottovoce`.)

The bundle id changed from `dev.samir.sottovoce` on 2026-08-07, after 0.1.0 had
shipped: reverse DNS of a domain actually owned. It is also the Keychain service
string, so upgrading from 0.1.0 means re-granting Microphone and Accessibility,
re-entering the API keys and losing the UserDefaults prefs — done deliberately
while the only installation was the author's. The cask zaps both plists.

macOS menu bar dictation app backed by OpenAI, Gemini or an on-device model. Hold a hotkey to dictate (push-to-talk), double-tap it to dictate
hands-free until you double-tap again; transcribed text is inserted at the
cursor of the frontmost app. A floating pill overlay (configurable corner)
shows the current mode.

## Build & run

- Plain SwiftPM (no Xcode project): `make bundle` builds and assembles
  `dist/Sottovoce.app`; `make run` also launches it.
- The `.app` bundle is required — TCC (mic + Accessibility) won't grant
  permissions to a bare executable. `Packaging/Info.plist` is copied into the
  bundle by the Makefile.
- **Signing, notarisation, DMG and cask** follow the shared setup documented in
  the `macos-app-release` skill (Developer ID on dev builds too, hardened
  runtime always, app and DMG notarised separately, releases built locally so
  the key never reaches CI). `make release` → `dist/Sottovoce-<version>.dmg`.
  Only what is specific to Sottovoce is repeated here:
  - **Entitlements** (`Packaging/Sottovoce.entitlements`): the hardened runtime
    blocks the mic and outgoing Apple events unless claimed, hence
    `com.apple.security.device.audio-input` and
    `com.apple.security.automation.apple-events`. **No App Sandbox** — the
    CGEvent tap and Accessibility-based insertion can't work inside one.
  - The signing identity matters more here than for an app without permissions:
    a self-signed cert was tried first and every rebuild re-prompted for the
    Keychain password even after "Always Allow", because Keychain ACLs use
    `teamid:` partition lists. The paid membership issues Developer ID certs
    under the same team as the earlier free Apple ID (`22K9H4B864`), so the
    switch cost no re-grant of Microphone + Accessibility. (The `(272RW235BP)`
    in the `Apple Development` cert's name is a certificate id, not the team —
    only Developer ID cert names carry the Team ID in parentheses.)
  - `Packaging/make-dmg.sh` is a copy of the canonical one in the skill;
    `/Volumes/Sottovoce` is the volume it lays out. At `zlib-level=9` the image
    came out smaller on HFS+ than on APFS too (2.6 MB vs 3.0).

## Non-obvious decisions

- **Provider abstraction**: dictation goes through the `TranscriptionSession`
  protocol. OpenAI and Gemini each have two models, a live one and a batch
  one, and the user never picks between them: `InsertionTiming` ("While you
  speak" / "When you stop") does, because a live model costs more and is only
  worth it when the text goes in live. `TranscriptionProvider.modelName` has
  the four names.
  - While you speak: `TranscriptionClient` (OpenAI, append-only deltas typed
    word by word) and `GeminiLiveClient` (a segment per pause).
  - When you stop: subclasses of `BatchTranscriptionClient` (PCM buffered in
    memory, transcribed on stop, 30 min cap): `OpenAIBatchClient`,
    `GeminiClient` and the on-device `ParakeetClient`.
  - The on-device provider has no live model (`supportsLive`), so Settings
    shows the choice locked on "When you stop". The stored choice is left
    alone and comes back with a provider that can follow it; a dictation reads
    `Prefs.effectiveTiming`, once, at its start.
  - `OpenAIBatchClient` sends WAV up to 24 MB (the API takes 25) and AAC past
    that. AVFoundation only encodes to a file, so a dictation longer than
    about eight minutes passes through the temporary folder.
  Per-provider API keys are separate Keychain accounts under the same
  service. The context prompt is OpenAI-only, and delay belongs to its live
  model. Keywords are one
  field sent wherever the API takes a vocabulary: OpenAI `keywords`, Gemini
  `customVocabulary`/`custom_vocabulary` (1000 max); Parakeet scores them
  against the audio with a second model (see the on-device provider).
- **On-device provider** (`parakeet`): Parakeet Ultra on CoreML/ANE via
  [FluidAudio](https://github.com/FluidInference/FluidAudio). Chosen over
  Whisper (WhisperKit) because it beats large-v3 on accuracy at a quarter of
  the size, streams natively, and — being a transducer — doesn't hallucinate
  text during silences, which is the failure mode that matters for
  push-to-talk. Ultra is Parakeet TDT 0.6B v3 after more training: the same 25
  European languages (v2 is English-only) and speed, fewer errors. Trade-off:
  no CJK.
  - `ParakeetEngine` (actor) is a singleton that keeps the models **resident
    across dictations** — loading them costs seconds, so per-session loading
    would put that on every hotkey press. `loadTask` dedupes a dictation
    started while Settings is still downloading.
  - They are loaded **ahead of the first dictation**
    (`AppState.preloadLocalModelIfNeeded`): at launch when the provider is
    already `.parakeet`, when Settings switches to it, and when a dictation
    starts. Otherwise the first load happens inside `transcribe`, which for a
    batch provider runs *after* the user stops speaking — the wrong moment to
    do work the user is waiting on. Cheap to over-call, `loadTask` dedupes.
  - Preloading costs far less memory than the model size suggests: CoreML
    memory-maps the weights, so the process stays around 90 MB RSS rather than
    growing by the ~620 MB the models occupy on disk, and those pages are
    evictable. For the same reason neither RSS nor `lsof` can tell you whether
    the models are resident — the files aren't held open once loaded.
    `ParakeetEngine.isLoaded` is the signal.
  - Models are ~620 MB, cached by FluidAudio under
    `~/Library/Application Support/FluidAudio/Models/parakeet-ultra`.
    That cache is **shared with any other FluidAudio app** (Hex, Spokenly,
    Voice Ink…), so it may already be populated. The download is explicit in
    Settings → Providers, never lazy on a hotkey press (it takes ~75 s cold).
  - Audio: capture produces 24 kHz PCM16 but Parakeet wants 16 kHz Float32, so
    `ParakeetEngine` converts and resamples via FluidAudio's `AudioConverter`.
  - Batch semantics: it subclasses `BatchTranscriptionClient`, which grew an
    overridable `processBuffer(_:)` (default = WAV + multipart upload) plus
    `deliver`/`fail` so on-device providers reuse the buffering without the
    HTTP path. No live preview; ~110× realtime, so a normal dictation resolves
    in a fraction of a second.
  - **Keywords work through a second model** (`VocabularyBoost` in
    `LocalASR.swift`), not through prompting: a transducer cannot be asked
    how likely a given word is at a given point. FluidAudio's Parakeet CTC
    110M head gives per-frame posteriors any term can be aligned against, so
    the TDT transcript is kept and `VocabularyRescorer.ctcTokenRescore` swaps
    a word for a keyword only when the audio supports it. Greedy CTC
    decoding is useless by design (~113% WER per the library's own note):
    the models score, they never transcribe. This is the library's batch
    path (`TranscribeCommand.runBatch` in its CLI), so `ParakeetEngine` stays
    batch and nothing about insertion changes; the sliding-window manager is
    only needed for streaming.
    - The CTC models are a **separate download** (Settings → Providers,
      second section), cached by FluidAudio next to the TDT ones; without
      them keywords are silently ignored, and with an empty Keywords field
      the pass never runs. `CtcModels.download` reports no progress, hence
      the spinner. Any failure in the pass logs and returns the plain
      transcript: a boost must never cost a dictation.
    - The boost is built for one keyword list and kept resident with the
      models; a changed list rebuilds it on the next dictation. Thresholds
      come from `ContextBiasingConstants.rescorerConfig(forVocabSize:)`,
      which tightens as the list grows.
    - **The library defaults over-fire on short lists of English names in
      Italian speech.** Its "spotter rescue" replaces a word on acoustic
      evidence alone, with no string-similarity floor: "Bitwarden" came
      out as "Hammerspoon", "quindi" as "Linkding", "potrebbe" as
      "Parakeet". Even with the rescue floored at 0.30 (the library's
      short-vocab advice) those kept coming, so it is off. Its 0.50
      similarity gate let "parole" → "Parakeet" through at exactly 0.50.
      Similarity is normalised Levenshtein; the misses worth fixing
      (beatwarden, herd, gitab, linkedin, parakit, hammersbone) all score
      0.73 or above, the false positives 0.50 or below, so
      `VocabularyBoost.minSimilarity` is 0.70. Short terms also get the
      cbw taper (pivot 5 / exponent 2) so they can't beat a correct word.
    - The context prompt still doesn't apply.
  - `TranscriptionProvider.requiresAPIKey` gates the Keychain check in
    `AppState.startSession` and the first-run "open Settings" nudge.
- **Interim semantics**: interims are *revisions*, not append-only
  deltas — they must never be typed. The protocol has a dedicated
  `onInterim` (display-only, feeds the overlay preview); stable segments go
  through `onCompleted` and are inserted per phrase during dictation.

- **Gemini Transcribe 1**. One AI Studio key covers both models. Keywords map
  to `customVocabulary` (1000 terms max, ~100 optimal); there is no context
  prompt and no latency knob. The two use different modes on purpose:
  - Batch sends `smart`, which strips disfluencies, formats the text and
    applies spoken corrections. It also carries out a spoken editing
    instruction ("make it more formal" rewrites the dictation), and the API
    has no switch for that.
  - Live sends `VERBATIM`. In `SMART` every final restates the whole session,
    earlier phrases possibly rewritten, and those are already typed: each
    pause would insert everything again. Fillers are dropped by the vocabulary
    pipeline instead.
  - `GeminiLiveClient` — `gemini-transcribe-live-1` over the generic Live
    API socket (`…GenerativeService.BidiGenerateContent?key=`, key in the
    query string, not a header). Nothing may be sent until the server answers
    the `setup` frame with `setupComplete`, so audio is queued exactly like
    OpenAI's pre-`session.updated` buffer. Of its two
    transcripts, `serverContent.interimInputTranscription` restates the
    segment in progress from its start (→ `onInterim`, display only) and
    `serverContent.inputTranscription` is one stable segment, per pause and
    never cumulative (→ `onCompleted`).
    - **Ending the stream is the fiddly part.** `finish()` sends
      `{"realtimeInput":{"audioStreamEnd":true}}`, and `turnComplete` — which
      the general Live API docs point at — *never arrives for this model*.
      What closes a segment is `generationComplete`, which also fires at every
      pause mid-dictation, so it only means "done" while finishing.
      Worse, when the last segment was already finalized before
      `audioStreamEnd` (a dictation ended on a beat of silence) the server
      sends **nothing at all** and never closes the socket, so a timeout is
      the only way out. Hence two waits: 5 s when an interim is still open,
      0.8 s when none is — measured, a final lands 0.2–0.3 s after
      `audioStreamEnd`, and a one-word dictation can produce a final with no
      interim before it at all, which is why the short wait exists rather
      than closing immediately.
    - **24 kHz, though the docs say 16**: the rate travels in the mime type
      and the server accepts the capture's own 24 kHz (verified). A resampler
      was written first and then deleted — no other provider needs one.
    - Sessions are capped at 10 minutes.
    - Quota and billing failures arrive as a WebSocket **close reason**, not
      as an error frame, hence the close reason being surfaced verbatim.
  - `GeminiClient` — `gemini-transcribe-1` over the Interactions API.
    Inline base64 audio (`input[].data`) works and is what a normal dictation
    uses, even though the docs only show audio passed by reference. Past
    12 MB of WAV (~4 min) the request would blow the ~20 MB body limit, so it
    falls back to the documented path: Files API resumable upload (`start`,
    then `upload, finalize`, the target URL coming back in the
    `X-Goog-Upload-URL` header), transcribe by `uri`, delete the file (they
    would expire in 48 h anyway). A file still `PROCESSING` is polled to
    `ACTIVE`, since the Interactions API rejects it otherwise — short audio
    comes back `ACTIVE` straight from the upload.
    - The transcript is read from `steps[].content[].text`. The `output_text`
      the docs mention is synthesised by the SDKs and is not on the wire.
- **OpenAI live wire protocol** (docs pages are thin; assembled from the realtime
  transcription guide): WebSocket to
  `wss://api.openai.com/v1/realtime?intent=transcription` with
  `Authorization: Bearer`. On open, send `session.update` with
  `session.type: "transcription"`, model `gpt-live-transcribe`, PCM16 mono
  24 kHz (`audio/pcm`, rate 24000), and **`turn_detection: null`** — the model
  rejects server VAD ("turn detection is not supported by this model"); it
  streams live deltas on its own and the buffer is committed manually on stop.
  Audio goes as base64 in `input_audio_buffer.append`; results arrive as
  `conversation.item.input_audio_transcription.delta` / `.completed`
  (completed fires after the manual commit).
- **Model tuning params** (all optional, inside
  `session.audio.input.transcription`, exposed in Settings → Transcription,
  sent only when set): `languages` (ISO codes), `prompt` (free-text context),
  `keywords` (literal terms; `<`, `>` and newlines are stripped — the API
  forbids them), `delay` (`minimal`/`low`/`medium`/`high`/`xhigh`, latency vs
  accuracy). The model returns no word timestamps, speaker labels, or
  confidence scores. Options are captured at session start
  (`TranscriptionClient.Options.fromPrefs()`), so settings changes apply from
  the next dictation.
- **Insertion strategy** (per `InsertionTiming`):
  - *While you speak* (default): text is typed into the frontmost app as it
    arrives. OpenAI's deltas are assumed append-only. On `completed`, if the
    final transcript extends the typed text, only the missing tail is typed; if
    the model revised earlier text, the typed text stands (no retro-editing).
  - *When you stop*: the whole transcript is pasted once.
  On stop, a live OpenAI session sends a manual `input_audio_buffer.commit`;
  "buffer too small/empty commit" API errors are expected then and silently
  ignored.
- **Vocabulary pipeline** (`Vocabulary.swift`, Settings → Vocabulary): filler
  removal and the user's "phrase → replacement" rules, applied to every
  provider's output between the client and `TextInserter`. It is the
  corrective layer for what Keywords don't prevent (`beatwarden` →
  `Bitwarden`); a rule with a long or multi-line replacement doubles as a
  snippet. Matching is whole-word, case-insensitive, longest phrase first;
  the punctuation around a matched phrase is kept, and a replacement written
  in lowercase takes a capital when the misheard word had one.
  - **Live typing holds back words.** Deltas are typed as they arrive, so a
    phrase straddling two deltas could not be fixed once its head is in the
    target app. `push` releases only what no rule can still change: the last
    K complete words (K = longest phrase) and any word not yet closed by
    whitespace stay in `pending` until the next delta or `flush`. With no
    rules and fillers off the pipeline is a pass-through, so latency is
    unchanged. `AppState` compares the final transcript against `itemRaw`
    (the deltas as received) rather than against what was typed, since the
    two no longer coincide; the tail then goes through the pipeline too.
  - Pasted dictations and per-segment providers run the whole text through
    `process` at once, in one pass so that plain text is one event: each
    text event is its own ⌘V, and two back-to-back pastes overwrite the
    clipboard before the target reads the first, so the last piece came out
    twice ("due parole. due parole.") while `process` was `push` + `flush`. Segments are not held back across each other, so a
    phrase split by a Gemini Live pause is missed — accepted.
  - Fillers are rules with an empty replacement: the matched words go, a
    filler that opened the text takes the next word's leading space with it,
    and one that opened a sentence hands its capital to the next word.
  - **Voice commands** are rules of kind `key`: the phrase is dropped
    together with the whitespace around it and `TextInserter.press`
    synthesises the keystroke (Return, Return twice, Tab, ⌘Return) with the
    same marked CGEvents as ⌘V. `AppState` records a newline (or tab) in
    `insertedText` so the preview and history show the break and the next
    word gets no joining space. Every install starts with "a capo" / "new
    line" → Return and "nuovo paragrafo" / "new paragraph" → Return twice,
    seeded through `registerDefaults` so deleting them sticks.
  - Rules are JSON in UserDefaults (`vocabularyRules`); rules saved before
    commands existed decode with `kind` defaulting to `replace`. Fillers are
    a comma-separated string (`fillerWords`) behind the `removeFillers`
    toggle, on by default with "ehm, uhm, um, uh".
  - `swift test` covers the pipeline (`Tests/SottovoceTests`); it is the only
    test target, added for this because the holdback is easy to get subtly
    wrong and impossible to check by dictating.
- **Hotkey**: a CGEvent tap on the main run loop (needs Accessibility).
  Modifier hotkeys (default: Right ⌥) are tracked via `flagsChanged` and never
  swallowed; regular-key hotkeys are swallowed (down and up) unless pressed
  with ⌘/⌃/⌥/⇧, so a letter hotkey doesn't break normal typing/chords.
  Caps Lock can't be a hotkey (it toggles rather than press/release).
  Tap-vs-hold: hold ≥ 0.30 s = push-to-talk; two taps within 0.40 s = lock.
  A single tap starts capture immediately (so the first words of a
  double-tap-lock aren't lost) and is discarded if no second tap arrives.
  Esc cancels any active dictation (consumed only in that case).
- **Synthetic events**: pasted ⌘V / typed unicode events are marked with
  `eventSourceUserData = 0x54524E53` so our own tap ignores them; pasting
  sets `flags = [.maskCommand]` explicitly so a still-held hotkey modifier
  doesn't merge into the synthetic keystroke.
- **Audio buffering before session ready**: mic capture starts immediately on
  key-down; chunks are queued in the client until `session.updated` arrives,
  then flushed — nothing said during connection setup is lost.
- **Input device selection** (`AudioDevices.swift`, Settings → Dictation):
  without it the engine implicitly takes the system default, which means
  connected AirPods capture through their headset profile and drag any music
  playing through them down with it for the whole dictation.
  - **A priority list, not a single choice** (`microphonePriority`, JSON in
    UserDefaults): each dictation uses the first connected entry, and the
    system default when none is, so unplugging a USB microphone falls back to
    the next one and plugging it back in restores it, with no notice either
    way. Only microphones the user adds are in the list (Settings → Add
    microphone, reordered with the arrows): listing every input made a long
    list of virtual devices nobody dictates with. It replaced a single picker
    (`inputDeviceUID`, "System default" or one pinned device) on 2026-11-17:
    an unplugged pinned device raised an error on every dictation. The first
    resolution seeds the list with that preference and deletes it.
  - Entries are matched by **UID**, never by `AudioDeviceID`: the numeric id
    is assigned at runtime and gets reused across reboots and reconnections.
    The UID of a USB device without a serial number embeds its location id
    (`AppleUSBAudioEngine:…:1120000:2`), so it changes on another port; hence
    a second pass by `kAudioDevicePropertyModelUID` among devices no other
    entry claimed, which adopts the new UID. `MicrophonePriority.resolve` is
    pure and covered by `swift test`.
  - `AVAudioEngine` creates a private aggregate per process
    (`CADefaultDeviceAggregate-<pid>-0`) that reports input streams;
    `AudioDevices.inputs()` drops private aggregates so it never shows up as a
    microphone.
  - **One `AVAudioEngine` for the app's lifetime**, in `AudioCapture` and in
    `InputLevelMonitor`. A fresh engine per start was tried and froze the app
    when the TONOR was plugged back in: `inputNode` of a new engine binds to
    the system default and spun in `AVAudioIOUnit_OSX::_GetHWFormat` while
    the device was enumerating. For the same reason Settings refreshes the
    list 0.5 s after the last device notification, not on each one, since
    the meter restarts when the microphone in use changes.
  - The device is set on `inputNode.auAudioUnit` **before** anything reads
    `outputFormat(forBus:)` — the format belongs to the device, so reading it
    first would build the converter for the wrong one. It's always set
    explicitly, because the audio unit remembers the last device it was given.
  - Input-capable devices are told apart from output-only ones by an empty
    input `kAudioDevicePropertyStreamConfiguration`.
  - A device that disappears mid-dictation throws nowhere and simply stops
    delivering audio; `AVAudioEngineConfigurationChange` is the only signal, so
    `AudioCapture.onInterrupted` listens for it and ends the session with an
    error.
- **Input level meter** (`InputLevelMonitor.swift`, below the microphone list): its own
  `AVAudioEngine`, because `AudioCapture` only exists during a dictation and the
  meter has to work when nothing is being dictated. Display only — gain belongs
  on the device.
  - **Peak, not RMS.** The overlay's level is RMS, which averages away the short
    transients that actually clip, so an RMS meter reads comfortable while the
    signal is already flat-topped. Fast attack, decay at `level * 0.82` per
    buffer so peaks stay readable; the top segments go red only once samples
    have really reached full scale, not merely because it's loud.
  - Only one engine on the device at a time: while a dictation runs the monitor
    stops and the meter shows `AppState.level` instead.
  - The microphone is **live whenever the Dictation tab is open**, so macOS
    shows its orange indicator, exactly as System Settings does. It's stopped
    from the tab's `onDisappear` *and* the window's, so a missed callback can't
    leave it running. It only starts if microphone access is already granted,
    checked directly rather than through the timer-refreshed `micAuthorized`,
    so opening Settings never triggers a surprise permission prompt.
- **Overlay**: borderless non-activating `NSPanel`, `.statusBar` level,
  joins all Spaces + fullscreen, click-through, placed on the screen containing
  the mouse pointer. The panel is oversized (600×150) with 20 pt inner padding
  so the pill's shadow isn't clipped; visibility is animated in SwiftUI.
- **Pause media while dictating** (off by default): implemented with
  AppleScript via `osascript`, not the private MediaRemote framework —
  system-wide "Now Playing" control is restricted to entitled processes since
  macOS 15.4, so only scriptable players are supported (Spotify, Music, VLC;
  browser media can't be paused reliably). State-aware: only players that were
  actually playing get paused, and only those get resumed on teardown (VLC's
  `play` toggles, hence its guarded resume script). Apps that aren't running
  are never scripted — an Apple event would launch them. Scripts run on a
  background queue because a pending Automation-consent dialog would otherwise
  block the main thread (where the event tap lives). Needs
  `NSAppleEventsUsageDescription`; macOS prompts once per player.
- **API key** lives in the Keychain (service `com.samirettali.sottovoce`), not
  UserDefaults. Other prefs are UserDefaults (`hotkeyKeyCode`,
  `overlayPosition`, `insertionTiming`, `playSounds`, `languages`).
- **Dictation history** (`DictationHistory.swift`, Settings → General): off by
  default ("Until you quit" keeps the last 20 in memory), because dictated text
  can be sensitive. With a limit or "Unlimited" it is one JSON file sealed with
  AES-GCM, `~/Library/Application Support/Sottovoce/history.enc`, its key in
  the Keychain account `history-key`.
  - `Sottovoce history list [--json]` and `history remove <id>` are for scripts
    and for Sottomano's `dictations` list. They are arguments of the app's own
    executable because its signature reads the key without a prompt. Any
    process of the user can run them: the seal protects the file, not the
    dictations from other apps.
  - `SottovoceHistoryCommand` in `Info.plist` says the executable knows the
    command. A version without it would start a second copy of the app instead,
    hence a second event tap, so Sottomano checks the key first.
  - App and command both write, so every change reads the file again under
    `flock`, and the command posts a distributed notification for the app to
    reload. A file that cannot be decrypted is never written over: only Clear
    History, or going back to "Until you quit", deletes it.
    The history's state lives on its queue and the published values are a
    copy: a limit counts only once its write has succeeded, and the same access
    to the file counts and cuts the dictations. Dictations a failed write left
    out stay in memory (`unsaved`) and go in with the next one.
  - The search lives in a window opened from Recent Dictations, since a menu
    cannot hold a text field.
- Paste insertion saves/restores the clipboard with a 0.4 s delay, every item
  in every type (`PasteboardLoan`), so a picture or a file comes back too. A
  copy made during the delay wins over the restore. `TextInserter` runs
  insertions in order and holds anything that follows a paste for 0.15 s, so
  the target reads the clipboard before the next paste overwrites it;
  back-to-back segments keep the *original* user clipboard.
  What is restored is marked `TransientType`, or a clipboard manager would
  record it again after every dictation, and carries the change count of the
  original copy, which tells Sottomano whether it has already seen it. Reading
  stops after 0.3 s, since an application may render each type on demand: the
  text, the file, each item's first type and the markers are always read.
  `PasteboardLoan.swift` is copied in Sottomano: a fix to one belongs in the
  other. A Sottomano paste within the same 0.4 s is not handled: the text lent
  by the first app stays on the clipboard.
  The borrowed clipboard also carries `org.nspasteboard.TransientType` and
  `ConcealedType` ([nspasteboard.org](https://nspasteboard.org)), so clipboard
  managers that honour them don't retain a dictation that is only passing
  through.
  `keepInClipboard` (Settings → Output, default off) copies the whole
  dictation once it is finished (`TextInserter.keep`), whichever way it went
  in. The copy lands before the last paste gives the clipboard back, and a
  copy made in the meantime wins.
