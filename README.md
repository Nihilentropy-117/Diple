# Diple

Snip quotes from audiobooks and podcasts. Press a button while listening; a server turns that moment
into a sentence-aligned quote with an audio clip. Self-hosted, no minute limits.

This repo holds build phases 0 to 2: the contracts, the server core, and the iOS player.

## What was tested, and what was not

| Part | State |
| --- | --- |
| Snip service (Rust) | 32 unit tests pass, including search; review, extend and window audio run end to end. Run end to end against Audiobookshelf 2.39.0 with real Whisper (`base.en`, CPU) on synthesized speech, m4b and mp3. |
| STT worker (Python) | 8 tests pass; used for the end-to-end runs above. |
| Contracts | OpenAPI validates; live API responses and real sidecar files validate against the schemas. |
| iOS core logic (`DipleCore`) | 68 tests pass on Linux, plus 2 live tests against Audiobookshelf and the snip service. |
| iOS app (`Diple` target: SwiftUI, AVPlayer, lock-screen controls) | Compiles on Xcode 26.6 in CI. **Never run on a device.** |
| Search, export formats, held-snip queue, note endpointing (`DipleCore`) | Covered by the unit tests above. Search was not run against a live server from the app. |
| Offline snip copy, queued edits, the phone's version of the server's transcript correction (`DipleCore`) | Covered by the unit tests above. Never run against a live server. |
| Offline Snips list, review and export; sync with the server (app screens) | **Not compiled yet, never run.** Needs a `[build]` commit on `main`, then the phone. |
| Search bar, export sheet, note box, spoken notes (app screens) | **Not compiled yet, never run.** The next `[build]` commit on `main` compiles them. Saving a folder into Files, the microphone with the phone locked, and Bluetooth hands-free all need the phone. See the checklist below. |
| Docker images and compose files | **Never built.** No Docker daemon was available. The same code ran directly on the host. |
| Transcribing from the phone: Apple's on-device recognizers, an OpenAI-compatible server, the Settings menu | Core logic has unit tests, which run on Linux in CI. The server's handling of a phone-made transcript has 3 unit tests and ran end to end with hand-written words on an MP3, with no STT worker running. The recognizers themselves **were never run**: they need the phone. |
| GPU transcription | **Not run.** CPU only. |
| Steering-wheel buttons, CarPlay, Bluetooth | **Not run.** Needs the phone and the truck. See the checklist below. |

## Layout

```
contracts/     openapi.yaml (the API every client is written against), sidecar.schema.json
server/        snip service: Rust, axum, SQLite index, ffmpeg
stt-worker/    Whisper worker: Python, faster-whisper
ios/           SwiftPM app for xtool: DipleCore (logic) + Diple (UI and audio)
scripts/       smoke.sh: make one snip by hand
compose.yml    both containers; compose.gpu.yml adds the NVIDIA device
```

## How a snip works

1. The phone records the item, the playback position, and a UUID. It writes that to disk, then uploads it.
2. The server asks Audiobookshelf which file that is, and finds the same file in its own mount.
3. It transcribes a window around the press: `capture + 30` seconds before, 15 after. A file with an embedded subtitle track supplies the words itself.
4. The start snaps back to the beginning of the sentence in progress at `press - capture`. The end runs forward to finish the sentence being spoken at the press.
5. It cuts an AAC clip and writes everything to a sidecar beside the audio.

The phone can make the words itself instead of step 3. Settings, Transcription offers four choices:

| Choice | Who transcribes |
| --- | --- |
| Local (high quality) | Apple's long-form on-device model. Needs iOS 26 and a supported iPhone and language. |
| Local (low quality) | Apple's older on-device recognizer. Weaker punctuation, so more snips are cut at pauses. |
| Remote (Diple server) | The server, as above. The default. |
| Remote (OpenAI server) | Any OpenAI-compatible `/audio/transcriptions` endpoint, called from the phone. It must return word timestamps. |

Choices the phone cannot use are greyed out, with the reason below the menu. With any choice but the
Diple server, the phone cuts the same window out of its downloaded copy, transcribes it, and sends
the words with the snip; the server snaps and cuts from them and runs no speech-to-text. The Diple
server is still what cuts the clip and stores the snip. Until it is reachable the snip waits on the
phone, showing the quote the phone heard. Items that are streamed rather than downloaded, and
anything the phone fails on, are transcribed by the server as before.

Storage, per audio file:

```
Author/Title/
  book.m4b
  .snips/
    book.m4b.json      every snip for this file, with the transcript window
    <snip id>.m4a      one clip per snip
```

Audiobookshelf's scanner skips dot-folders, so it never sees these. The SQLite database is an index
only. Delete it and the server rebuilds it from the sidecars at startup.

Each snip records the audio file's SHA-256, so a later re-cut of that file is detectable.

## Server setup

Requirements: Docker, an Audiobookshelf server, and the library folders it uses.

```sh
cp .env.example .env      # fill in DIPLE_TOKEN, BOOKS_DIR, PODCASTS_DIR, ABS_URL, ABS_TOKEN, PUID, PGID
docker compose up -d --build
docker compose logs -f diple
```

- `ABS_TOKEN`: create an API key in Audiobookshelf under Settings, API Keys.
- `ABS_BOOKS_PATH` / `ABS_PODCASTS_PATH`: where Audiobookshelf's own container mounts those folders. The server uses them to translate the paths Audiobookshelf reports.
- `PUID` / `PGID`: must be able to write into the library, because `.snips/` lives there. To keep the library read-only, set `DIPLE_SIDECAR_MODE=central` on the `diple` service; sidecars then go under `./data/diple/sidecars/`.
- If Audiobookshelf runs in another compose project, put both on a shared Docker network or point `ABS_URL` at the host address.

Check it without the app:

```sh
DIPLE_URL=http://localhost:8787 DIPLE_TOKEN=... scripts/smoke.sh "Some Author/Some Book/book.m4b" 600
```

### Embedded subtitles

If the audio file carries a text subtitle track, the snip's words come from it and nothing is
transcribed. This is the case for an M4B with a `mov_text` track made from an SRT or VTT:

```sh
ffmpeg -i book.m4b -i book.srt -map 0 -map 1 -c copy -c:s mov_text -metadata:s:s:0 language=eng out.m4b
```

- A cue times only its first and last word, so words inside a cue are spread across it by length. Snip edges that fall on a cue edge are exact; edges inside a long cue are approximate.
- With several tracks, the one matching `DIPLE_STT_LANGUAGE` is used, otherwise the first.
- If no cue covers the window around the press, or the track cannot be read, the window is transcribed as usual.
- The track is read once per file and cached under `<data>/cache`. `SUBTITLES=off` in `.env` turns this off.

### Speech-to-text

Defaults to `small.en` at `int8`, which fits a 2 GB card and runs on CPU. In testing, `base.en` on two
CPU cores took 7 to 11 seconds per snip at the default 45-second reach. `small.en` will be slower on CPU.

- GPU: set `STT_CUDA=1` in `.env`, then `docker compose -f compose.yml -f compose.gpu.yml up -d --build`.
- Another machine: run only the `stt` service there with its port published, and set `STT_URL` here.
- The worker has no authentication. Publish its port only on a network you trust.
- If the worker is down, snips fail and are retried every 5 minutes, up to 10 attempts. `POST /v1/snips/{id}/retry` resets that.
- Failures that a retry cannot fix are not retried: a rejected API key, an unknown or disallowed model, a model without word timestamps. Fix the setting, then use the retry endpoint.

#### Local or hosted, per job

Snips and whole-file transcription are configured separately, so snips can go to a fast paid model
while long jobs run on the local worker. Whole-file transcription is not built yet; its settings are
read and checked at startup so they are ready for it.

```sh
STT_SNIP_BACKEND=hosted                       # local (default) or hosted
STT_SNIP_MODEL=microsoft/mai-transcribe-2.5   # hosted: required. local: a Whisper name, or empty
STT_FILE_BACKEND=local
STT_FILE_MODEL=
STT_API_BASE=https://openrouter.ai/api/v1     # any OpenAI-compatible API; this is the default
STT_API_KEY=...
```

A hosted model must return word timestamps (`response_format=verbose_json` with
`timestamp_granularities[]=word`); a snip fails with a clear error if it does not. If the model
punctuates its text but not its timed words, as OpenAI's `whisper-1` does, the punctuation is copied
onto the words so snips still end on sentences.

Hosted snips send the audio window around the press, about 90 seconds at the defaults, to that
provider. It is sent as FLAC, or as MP3 when the FLAC is over `STT_UPLOAD_MAX_MB` (default 24), which
only happens with windows widened to many minutes.

A local model named per job must be a Whisper name (no `/`) and must be listed in the worker's
`STT_ALLOWED_MODELS`; the worker refuses any other name. The worker keeps `STT_MAX_LOADED` models in
memory (default 1) and unloads the least recently used one to load another, so two jobs with
different models swap on each change. Raise it only if the models fit in memory together.

MP3 has no seek index, so the server decodes MP3s from the start to cut exactly. Long MP3s take
longer per snip. `DIPLE_ACCURATE_SEEK=never` trades accuracy for speed.

### Server settings

All optional unless marked. Set them on the `diple` service.

| Variable | Default | Meaning |
| --- | --- | --- |
| `DIPLE_LIBRARY_ROOTS` | required | Comma-separated library folders inside the container |
| `DIPLE_TOKEN` | none | Bearer token clients must send. Unset means no auth. |
| `DIPLE_ABS_URL`, `DIPLE_ABS_TOKEN` | none | Audiobookshelf address and API key |
| `DIPLE_PATH_MAP` | none | `abs_prefix=local_prefix` pairs, comma-separated |
| `DIPLE_STT_URL` | `http://stt:8000` | STT worker |
| `DIPLE_STT_SNIP_BACKEND`, `DIPLE_STT_FILE_BACKEND` | `local` | `local` or `hosted`, for snips and for whole files |
| `DIPLE_STT_SNIP_MODEL`, `DIPLE_STT_FILE_MODEL` | none | Model for that job; required when hosted |
| `DIPLE_STT_API_BASE` | `https://openrouter.ai/api/v1` | OpenAI-compatible API for hosted jobs |
| `DIPLE_STT_API_KEY` | none | Its key; required when any job is hosted |
| `DIPLE_STT_UPLOAD_MAX_MB` | 24 | Largest upload the hosted API accepts; larger windows go as MP3 |
| `DIPLE_STT_LANGUAGE` | auto | Force a language code |
| `DIPLE_SUBTITLES` | `auto` | `auto` uses a subtitle track embedded in the file instead of transcribing; `off` always transcribes |
| `DIPLE_CAPTURE_S` | 45 | Seconds before the press a snip aims to cover |
| `DIPLE_LOOKBACK_EXTRA_S` / `DIPLE_LOOKAHEAD_S` | 30 / 15 | Extra context transcribed before and after |
| `DIPLE_SIDECAR_MODE` | `beside` | `beside` or `central` |
| `DIPLE_ACCURATE_SEEK` | `auto` | `auto`, `always`, `never` |
| `DIPLE_CLIP_BITRATE` | `96k` | Clip AAC bitrate |
| `DIPLE_MAX_ATTEMPTS` / `DIPLE_RETRY_INTERVAL_S` | 10 / 300 | Automatic retry of failed snips |

## iOS app

Built with [xtool](https://github.com/xtool-org/xtool) from Linux. No Mac needed for development.

```sh
cd ios
xtool dev            # builds, signs, installs on the connected iPhone
```

In the app, open Settings and enter both server addresses, the Audiobookshelf API key, and the
Diple token. Then tap Test connections.

What it does:

- Audiobooks and Podcasts tabs over a saved copy of the library, so browsing works with no server in reach. Sort by title, author, series, recently added, recently played or length; filter to downloaded only.
- Plays books and podcast episodes with background audio and lock-screen controls.
- Always plays the server's original file, never a transcode, so positions mean the same thing on both sides.
- Downloads items for offline play. Per show, new episodes can download on their own. A storage limit removes finished items first, then the least recently played; pinned items stay.
- Review screen for each snip: listen, tap sentences to trim or extend, set an edge from the playhead, transcribe 60 more seconds either way, correct the transcript by editing the quote text, add a note, then approve or discard.
- Search on the Snips screen, across every snip on the server: quotes, notes, titles, authors and episode titles.
- Export from the Snips screen, as a folder of Markdown (one file per book or episode, optionally with the audio clips) or as one CSV file. It exports what the screen shows: the tab you are on and your search. **Export and delete** removes the exported snips from the server once the save has succeeded.
- Optional spoken notes: with the setting on, playback pauses after the chime and the phone listens for a note, turns it into text on the device, and resumes. It stops after two seconds of quiet, or when the snip button is pressed again.
- Optional folders: with the setting on, sorting by author or series shows one folder per value, with a last "No author" or "No series" folder.
- Snips on a double press of ▶▶ (configurable), from the lock screen or the in-app button, with a confirmation chime.
- Queues snips on disk and uploads them when the server is reachable.
- Keeps a copy of the server's snips on the phone: the list, each ready snip's transcript, and the audio for snips still to review. Audio for a saved snip is kept once it has been opened. The Snips list, search, the review screen and export work from that copy with no server.
- Syncs both ways. The server stays the one copy every client shares: the phone fetches what changed there when the app opens, when the network returns, and when the Snips screen opens or is pulled down, so snips made or edited from another client show up. Edits made offline (trim, text, note, approve, discard) show at once, marked "Waiting to sync", and are sent in order when the server is back. If the server refuses one, a banner says why.
- Resumes from whichever heard the item last, this phone or Audiobookshelf, and saves progress back.

Run the logic tests anywhere Swift is installed:

```sh
DIPLE_CORE_ONLY=1 swift test
```

### CI builds

`.github/workflows/ios.yml` does nothing on an ordinary push. Put a flag in the commit message:

- `[build]`: logic tests on Linux, then a compile check on a macOS runner.
- `[testflight]`: the same, then a signed archive uploaded to TestFlight.

Both can also be started by hand from the Actions tab. TestFlight uploads need three repository
secrets: `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_P8` (the full text of the `.p8` key file).

### Truck checklist

Do these in order the first time the app makes sound. They answer the open CarPlay question.

1. Bluetooth only, phone locked. Single press ▶▶: skips forward after a short pause. Double press: chime, and a snip appears in the Snips tab.
2. Same with CarPlay engaged. The app has no CarPlay icon; audio should still play and the wheel buttons should still work.
3. If double presses register as two skips, raise the double-press window in Settings. If single presses feel sluggish, lower it.
4. If the car never sends ▶▶ to the app, try ◀◀ as the trigger.
5. Drive through a dead zone, snip, and confirm it uploads on its own afterwards.
6. Turn on "Ask for a note after each snip" in Settings and allow the microphone and speech recognition. With the phone locked, snip and speak a note. The note shows on the snip in the Snips tab, and playback resumes on its own. If iOS refuses the microphone while the phone is locked, a banner says so and the snip still uploads, without a note.
7. Same over CarPlay. The car's microphone takes the note, and the audio returns to the car speakers afterwards.

### Known limits in this phase

- Downloads run while the app is open or playing. They are not background transfers yet.
- Formats iOS cannot decode (Ogg, Opus, WMA) will not play, because nothing is transcoded.
- Streaming an MP3 without downloading it can report positions a second or two off. Download MP3 items you plan to snip.
- Auto-download runs while the app is open and the server is in reach. It is not a background task yet.
- Offline, the review screen cannot transcribe further out, and a snip the phone has not synced yet (or a saved one never opened, for its audio) is not available. Exporting audio clips needs the server.
- Sync has no merge: edits made offline are applied on top of whatever the server holds when they arrive. The last change to a field wins, and edits to a snip another client deleted are dropped.
- Snips still waiting to upload are not exported.
- Search ignores case for plain ASCII letters only: "ÉCOLE" does not find "école".
- Spoken notes use the phone's own speech recognition, in the phone's language. A snip waiting for its note is held back from upload until listening ends.
- `NSAllowsArbitraryLoads` is on so plain-http home servers work.

## API

See `contracts/openapi.yaml`. The short version:

```
POST   /v1/snips              {source: {abs_item_id, abs_episode_id} | {path}, position_s, id?, capture_s?, window?}   window: words the client transcribed itself
GET    /v1/snips              ?item=&episode=&status=&reviewed=&q=&limit=&offset=
GET    /v1/snips/{id}         full snip, with transcript window
PATCH  /v1/snips/{id}         {note?, start_s?, end_s?, text?, reviewed?}
POST   /v1/snips/{id}/extend  {before_s?, after_s?}       re-transcribes a wider window
GET    /v1/snips/{id}/window  audio of the whole transcript window; accepts ?token=
DELETE /v1/snips/{id}
GET    /v1/snips/{id}/clip    audio; accepts ?token=
POST   /v1/snips/{id}/retry
POST   /v1/admin/reindex      rebuild the index from sidecars
```

The STT worker also exposes `POST /align` (audio plus its known text in, timed words out). Nothing
calls it yet; it is there for EPUB and publisher-transcript alignment in phase 6.
