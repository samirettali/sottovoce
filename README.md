# Sottovoce

Minimal macOS dictation. Lives in the menu bar, stays out of the way, and types
what you say into whatever app you're already in. A floating pill shows what
it's doing.

- **Hold** the dictation key (default: **Right ⌥**) → push-to-talk; release to
  insert the text at your cursor.
- **Double-tap** it → hands-free dictation; double-tap again to stop.
- **Esc** cancels a dictation without inserting anything.

Requires macOS 14 or later.

## Providers

Pick one in Settings → Providers. Each keeps its own API key, so you can switch
without re-entering anything. "Insert text" in Settings → Dictation decides when
the text arrives, and with it the model: the live ones cost more, so they are
only used while you speak.

| Provider | While you speak | When you stop |
| --- | --- | --- |
| OpenAI | `gpt-live-transcribe`, word by word | `gpt-transcribe` |
| Gemini | `gemini-transcribe-live-1`, phrase by phrase | `gemini-transcribe-1` |
| On-device | not available | Parakeet TDT 0.6B v3 |

With Gemini and "When you stop", a spoken instruction such as "make it more
formal" is carried out rather than written down.

The on-device provider needs no API key and no network: it runs on the Neural
Engine and nothing leaves your Mac. It covers 25 European languages. The models
are ~470 MB and download once from Settings → Providers; the cache is shared
with other apps built on FluidAudio, so it may already be on your machine.

## Install

Download the DMG from the [releases page](../../releases) and drag Sottovoce to
Applications. It's signed and notarised, so it opens without any warning.

Or build it yourself:

```sh
make run
```

## Setup

1. Enter the API key for your chosen provider in Settings (opens automatically
   on first run; keys are stored in the Keychain, never on disk).
2. Grant **Microphone** and **Accessibility** when prompted. Both are needed:
   one to hear you, the other for the global hotkey and to type into other apps.

Everything else is optional: dictation key, overlay corner, when the text is
inserted, whether each dictation stays on the clipboard,
sounds, pausing media players while you dictate, and language hints. OpenAI
additionally accepts a context prompt, literal keywords, and a latency/accuracy
trade-off. Keywords also reach the on-device model, through a second small
model downloaded from Settings → Providers that checks each keyword against
the audio.

What a provider keeps mishearing, fix once in Settings → Vocabulary: filler
words are dropped, and "phrase → replacement" rules rewrite the transcript
before it is inserted, whatever the provider. A rule whose replacement is a
whole block works as a snippet, and a rule that presses a key is a voice
command: "a capo" and "new line" press Return out of the box.

Dictations don't reach your clipboard unless you ask for it: pasting borrows the
clipboard for a moment and puts back what was there, and marks the text so
clipboard managers leave it out of their history.

## History

The menu keeps the last 20 dictations until you quit. Settings → General can
keep more of them, or all of them, in an encrypted file on your Mac. Recent
Dictations → Search Dictations… searches them.

Scripts can read the saved ones through the app's executable:

```sh
/Applications/Sottovoce.app/Contents/MacOS/Sottovoce history list --json
/Applications/Sottovoce.app/Contents/MacOS/Sottovoce history remove <id>
```

## Development

Plain SwiftPM, no Xcode project.

```sh
make bundle   # build and assemble dist/Sottovoce.app
make run      # the same, then launch it
make release  # signed, notarised, stapled DMG
```

The `.app` bundle is required even for development: macOS won't grant
microphone or Accessibility permission to a bare executable. See `AGENTS.md`
for how signing, notarisation and the rest of the pipeline fit together.

## License

MIT
