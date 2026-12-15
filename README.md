# Diple

Snip quotes from audiobooks and podcasts. Press a button while listening; the phone turns that
moment into a sentence-aligned quote with its audio. An iPhone player for Audiobookshelf. There is
no Diple server: everything happens in the app.

## What was tested, and what was not

| Part | State |
| --- | --- |
| Core logic (`DipleCore`): snapping, cutting, the snip store, search, export formats, carrying over an older build's data | 107 tests pass on Linux, plus 1 live test against Audiobookshelf. |
| App (`Diple` target: SwiftUI, AVPlayer, lock-screen controls, the screens for all of the above) | Compiles on Xcode 26 in CI. |
| Making a snip on the phone: cutting the audio out of a book, Apple's on-device recognizers, an OpenAI-compatible server | **Never run.** Needs the phone. The logic around the recognizers is covered by the unit tests. |
| Snipping an item that is streamed, not downloaded | **Never run.** The audio is cut from Audiobookshelf over the network; whether iOS does that well for every format is not known yet. |
| Steering-wheel buttons, CarPlay, Bluetooth | **Not run.** Needs the phone and the truck. See the checklist below. |

## Layout

```
ios/       SwiftPM app for xtool: DipleCore (logic) + Diple (UI and audio)
docs/      the project website
```

## How a snip works

1. The phone records the item, the playback position, and a UUID, and writes that to disk.
2. It cuts a window of audio around the press out of the book: `capture + 30` seconds before, 15 after. A downloaded item is cut from the file on the phone; a streamed one is cut from Audiobookshelf's original over the network.
3. It turns that audio into timed words, with whatever Settings, Transcription says.
4. The start snaps back to the beginning of the sentence in progress at `press - capture`. The end runs forward to finish the sentence being spoken at the press.
5. The snip, its words and the audio of the window are kept on the phone.

A snip that fails at step 2 or 3 is kept with the reason shown, and is tried again when the app
opens, when the network returns, when the Snips list is pulled down, or when a different
transcription choice is picked. "Try again" on the snip does it at once.

Settings, Transcription offers three choices:

| Choice | Who transcribes |
| --- | --- |
| On this iPhone (high quality) | Apple's long-form on-device model. Needs iOS 26 and a supported iPhone and language. The default; where it cannot run, the low-quality recognizer is used. |
| On this iPhone (low quality) | Apple's older on-device recognizer. Weaker punctuation, so more snips are cut at pauses. |
| OpenAI-compatible server | Any `/audio/transcriptions` endpoint, called from the phone: a hosted one, or one you run yourself. It must return word timestamps. |

Choices the phone cannot use are greyed out, with the reason below the menu. Picking an on-phone
choice asks for speech recognition and fetches the model there, so neither happens mid-drive.

With the OpenAI-compatible choice, the audio window around each press, about 90 seconds at the
defaults, is sent to that server. The model must answer `response_format=verbose_json` with
`timestamp_granularities[]=word`; a snip fails with a clear error if it does not. If the model
punctuates its text but not its timed words, as OpenAI's `whisper-1` does, the punctuation is copied
onto the words so snips still end on sentences.

### Where snips live

In the app's own storage on the phone, and nowhere else:

```
Application Support/Snips/
  list.json                          every snip, without its transcript
  detail-<snip id>.json              one snip: where and when it was made, and the words of its transcript window
  window-<snip id>-<from>-<to>.m4a   the audio of that window
  list.backup.json                   the list as it stood when the app last opened
  saving.json                        present only while one snip is being rewritten
```

The audio kept is the whole transcript window, not only the snip, so edges can be moved later
without the book. Export cuts each snip's own clip from it.

**The phone holds the only copy.** Export is how snips leave it, and how they are backed up.

Because of that, the store does not fail quietly:

- A change is written to disk before the app shows it. If the write fails, for instance on a full phone, nothing changes and the Snips screen says what was not saved and why.
- A snip's transcript and its row in the list are written as one change. If the app dies in between, the next launch finishes the save.
- Every snip has a file of its own from the moment the button is pressed, and that file says which item it came from, where, and when. Snips kept by an earlier build are given one the first time this build opens.
- A list that cannot be read is renamed `list-damaged-<time>.json`, never written over. The list is rebuilt from the snips' own files, so every snip comes back as it was, including ones still waiting to be transcribed. A snip discarded before the damage stays discarded.
- New audio for a snip replaces the old in one step, and the old stays if that fails.
- Files from an older build are removed only after what they held is saved here. One that cannot be read is renamed `<name>.unreadable`.

## iOS app

Built with [xtool](https://github.com/xtool-org/xtool) from Linux. No Mac needed for development.

```sh
cd ios
xtool dev            # builds, signs, installs on the connected iPhone
```

In the app, open Settings, enter the Audiobookshelf address and an API key (Audiobookshelf,
Settings, API Keys), and tap Test connection. Then pick a choice under Transcription.

What it does:

- Audiobooks and Podcasts tabs over a saved copy of the library, so browsing works with Audiobookshelf out of reach. Sort by title, author, series, recently added, recently played or length; filter to downloaded only.
- Plays books and podcast episodes with background audio and lock-screen controls.
- Always plays Audiobookshelf's original file, never a transcode, so a position means the same thing streamed or downloaded.
- Downloads items for offline play. Per show, new episodes can download on their own. A storage limit removes finished items first, then the least recently played; pinned items, and items a snip is still waiting on, stay.
- Snips on a double press of ▶▶ (configurable), from the lock screen or the in-app button, with a confirmation chime.
- Review screen for each snip: listen, tap sentences to trim or extend, set an edge from the playhead, transcribe 60 more seconds either way, correct the transcript by editing the quote text, add a note, then approve or discard.
- Search on the Snips screen, across every snip: quotes, notes, titles, authors and episode titles.
- Sort and filter on the Snips screen. Sort by show or book, author, snip date or snip length. By show, each show is a folder with a folder per episode, and each book is a folder; by author, those sit inside a folder per author; by date, snips fall under Today, Yesterday, Earlier this week and then one heading per month; by length, under bands from "Under 15 seconds" to "Over 2 minutes". Filter to audiobooks or podcasts, to a date range, to snips with a note, or to quotes edited by hand. A search lays every match out under its heading.
- Export from the Snips screen, as a zip of Markdown files, one Markdown file, or one CSV file. It exports what the screen shows: the tab you are on, your search and your filters. The zip keeps the folders of the current sort (by show: a folder per show with a file per episode, and a file per book; by date: a file per month), optionally with the audio clips. The single Markdown file holds every quote under a heading per folder, with a table of contents. The finished export opens in the share sheet, to save to Files, AirDrop, or send to another app.
- Delete from the Snips screen: the trash button deletes every snip the screen is showing (the tab you are on, your search and your filters), after confirming how many. It is separate from export; export first if you want to keep them.
- Optional spoken notes: with the setting on, playback pauses after the chime and the phone listens for a note, turns it into text on the device, and resumes. It stops after two seconds of quiet, or when the snip button is pressed again.
- Optional folders: with the setting on, sorting by author or series shows one folder per value, with a last "No author" or "No series" folder.
- Resumes from whichever heard the item last, this phone or Audiobookshelf, and saves progress back.

Run the logic tests anywhere Swift is installed:

```sh
cd ios
DIPLE_CORE_ONLY=1 swift test
```

### Coming from a build that used a Diple server

Earlier builds sent each press to a separate snip service. This build carries over what such a
build left on the phone, once, at first launch:

- The copy it kept of the server's snips becomes the snips. Edits it had not sent yet are applied.
- Presses it was still waiting to upload become snips to transcribe.
- A snip whose transcript or audio was never copied to the phone keeps its quote, and can be searched and exported as text. It cannot be re-trimmed, and its audio clip cannot be exported.

Snips that exist only on the old server stay in its `.snips/` folders beside the audio. Nothing
reads them any more.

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
5. Snip a downloaded book in a dead zone with an on-phone transcription choice, and confirm the quote appears with no network.
6. Snip a streamed book, and confirm the quote appears. Then do the same in a dead zone, and confirm the snip shows its reason and finishes on its own once the network is back.
7. Turn on "Ask for a note after each snip" in Settings and allow the microphone and speech recognition. With the phone locked, snip and speak a note. The note shows on the snip in the Snips tab, and playback resumes on its own. If iOS refuses the microphone while the phone is locked, a banner says so and the snip is still made, without a note.
8. Same over CarPlay. The car's microphone takes the note, and the audio returns to the car speakers afterwards.

### Known limits

- Snips are on one phone. There is no sync and no second copy until you export.
- A snip needs the book's audio twice: when it is made, and when its transcript is widened. Downloaded items always work. Streamed ones need Audiobookshelf in reach.
- Whether a snip is transcribed while the phone is locked depends on iOS letting the recognizer run in the background. If it does not, the snip finishes when the app is next opened.
- A subtitle track embedded in an audio file is not used; the audio is always transcribed.
- Downloads run while the app is open or playing. They are not background transfers yet.
- Formats iOS cannot decode (Ogg, Opus, WMA) will not play, because nothing is transcoded.
- Streaming an MP3 without downloading it can report positions a second or two off. Download MP3 items you plan to snip.
- Auto-download runs while the app is open and Audiobookshelf is in reach. It is not a background task yet.
- When iOS will not cut a snip out of a file still on the server, the app fetches that whole file once to cut it on the phone. For a book in one large file that is a large fetch; download books you plan to snip.
- Snips not transcribed yet are not exported.
- Search ignores case for plain ASCII letters only: "ÉCOLE" does not find "école".
- Spoken notes use the phone's own speech recognition, in the phone's language.
- A server address typed without `http://` or `https://` is encrypted (https), unless it is on the home network (`10.0.0.5:13378`, `nas.local`, a Tailscale name), where servers have no certificate and it is taken as http. Plain http to anywhere else happens only when `http://` is typed out, and Settings then warns that the API key travels unencrypted. Settings shows the address as it will be used.
- `NSAllowsArbitraryLoads` is on so plain-http home servers work.
