# Plan: search, export, and snip notes

**Status: built.** Two things differ from the text below:

- The review screen has no microphone button. The keyboard's own dictation key works in the note box.
- CSV rows are ordered by book, then by position in the audio, not newest first.

This plan covers three features:

1. Search on the Snips screen.
2. **Export** and **Export and delete**, each as a folder of Markdown or as a CSV file.
3. Notes on snips: optional dictation right after a snip, and a note box on the review screen.

The web view is in `TODO.md`.

Build in the order below. Each step works and can be tested on its own.

---

## Decisions this plan makes

Change any of these before building.

| Question | Choice | Why |
| --- | --- | --- |
| What gets exported | What the Snips screen shows: the current tab (To review or Saved) and the current search, ready snips only | One rule, no selection mode. Search narrows it down. |
| Markdown layout | One `.md` file per book or episode, snips in order of position | Fits Obsidian and Logseq, and matches how people read highlights |
| Audio in exports | Off by default. One toggle adds `clips/<id>.m4a` beside the Markdown | Clips make the export large |
| CSV with clips | Not offered. CSV is always one file | Keeps CSV a plain spreadsheet |
| Where export is built | On the phone, in `DipleCore`, from the existing API | Testable on Linux; no new server endpoint |
| Search | On the server (`q` parameter), so it covers every snip and not only the 200 loaded | Export uses the same filter |
| Dictation engine | On-device `SFSpeechRecognizer` | Works in dead zones; no server change; no audio leaves the phone |
| Delete after export | Only after the file exporter reports success, and only the ids it wrote | Nothing is lost if the save is cancelled or fails |

---

## Step 1. Server: search parameter

**`server/src/api.rs`**: add `q: Option<String>` to `ListParams` and pass it on through `ListFilter`.

**`server/src/db.rs`**:
- Add `q: Option<String>` to `ListFilter`.
- When `q` is set and not blank, add one clause per call:

  ```sql
  AND (json_extract(json,'$.text')               LIKE ?n ESCAPE '\'
    OR json_extract(json,'$.note')               LIKE ?n ESCAPE '\'
    OR json_extract(json,'$.media.title')        LIKE ?n ESCAPE '\'
    OR json_extract(json,'$.media.author')       LIKE ?n ESCAPE '\'
    OR json_extract(json,'$.media.episode_title') LIKE ?n ESCAPE '\')
  ```

  Bind it once as `%<q>%` after escaping `\`, `%` and `_`. The bundled SQLite (rusqlite 0.44) has JSON functions built in. `LIKE` ignores case for ASCII only. That is fine for now.
- Search `text`, not the transcript window. Otherwise a match from outside the quote would show up.

**Tests** (new `#[cfg(test)]` module in `db.rs`, using an in-memory or temp-file DB):
- Matches on text, note, title, author and episode title.
- Ignores case.
- `%` and `_` in the query are taken literally.
- Combines with `reviewed`.
- A word that is only in the window does not match.

**`contracts/openapi.yaml`**: add the `q` query parameter to `GET /v1/snips`, described as "Case-insensitive substring of the quote, note, title, author or episode title."

**README**: add `q=` to the API summary line.

---

## Step 2. DipleCore: models, export formats, tests

All of this is logic with no UI, so it runs under `DIPLE_CORE_ONLY=1 swift test` on Linux.

### Models (`Models.swift`)

- `SnipSummary`: add `createdAt: String?` (`created_at`) and `trackStartS: Double?`, decoded from `file.track_start_s`. The list response already includes `file`. Add an `itemStartS` value equal to `(trackStartS ?? 0) + (startS ?? positionS)`, so exports show times on the book's timeline, not inside a single file of a multi-file book.
- `SnipDetail`: add `note: String?`.
- `SnipUpdate`: add `note: String?`. The synthesized encoder leaves out `nil`, which means "unchanged". An empty string clears the note, because the server already turns blank notes into none (`api.rs`, `update`). Document that on the property.

### Client (`DipleClient.swift`)

- `recent(limit:reviewed:query:)`: send `q` when it is not empty.
- `all(reviewed:query:) async throws -> [SnipSummary]`: page with `limit=1000` and a rising `offset` until a page comes back short. Export uses this.
- `clipURL(id:)`: the same as `windowAudioURL`, for `/clip`.
- `downloadClip(id:to:)`: GET the clip and write it to a file URL.

### Export formats (new `DipleCore/SnipExport.swift`)

```swift
public enum ExportFormat: String, CaseIterable, Sendable { case markdown, csv }

public enum SnipExport {
    /// Snips grouped by book or episode, each group sorted by itemStartS.
    public static func groups(_ snips: [SnipSummary]) -> [ExportGroup]
    public static func markdown(_ group: ExportGroup, clipsFolder: String?, exportedAt: Date) -> String
    public static func csv(_ snips: [SnipSummary]) -> String
    public static func fileName(_ group: ExportGroup) -> String   // safe on every filesystem
}
```

**Markdown file**, one per group:

```markdown
---
title: "The Book"
author: "Last, First"
episode: "Episode title"        # podcasts only
source: diple
exported: 2026-12-14
snips: 12
---

# The Book

> Quote text, as one blockquote paragraph.

— 1:02:33 · snipped 2026-11-30

**Note:** dictated or typed note

![clip](clips/0b6f….m4a)        # only with the clips toggle

---
```

- Groups are keyed by `media.title` plus `media.episodeTitle`. Snips with no media go in `Untitled.md`.
- File name: `Author - Title.md`, or `Show - Episode.md` for podcasts. Replace `/ \ : * ? " < > |` and control characters, trim to 120 characters, and add ` (2)` and so on when two groups collide.
- If a snip has no text, write "*(No speech found.)*" and still include the note and the clip.
- Quotes keep their line breaks, each line prefixed with `> `.

**CSV**, one file, `diple-snips-YYYY-MM-DD.csv`:
- Columns: `id, created_at, reviewed_at, title, author, episode_title, start, end, duration_s, text, note, text_edited`.
- `start` and `end` as `h:mm:ss` on the item timeline.
- RFC 4180 quoting (quote every field and double inner quotes), CRLF line endings, and a UTF-8 BOM so Excel and Numbers read the accents correctly.

### Tests (`CoreTests.swift`)

- CSV: commas, quotes, newlines and non-ASCII text survive a round trip through a simple RFC 4180 parser written in the test.
- Markdown: front matter, group order, ordering by item timeline across files, the empty-text case, clip links present only when asked for.
- File names: unsafe characters, long titles, collisions.
- `SnipUpdate` encoding: `note: nil` leaves the key out; `note: ""` sends `"note":""`.
- Decoding `SnipSummary` with and without `file` and `created_at`.

---

## Step 3. Snips screen: search and export

**`Views/SnipsView.swift`**

Search:
- Add `.searchable(text: $query, prompt: "Search quotes, notes, titles")`.
- Wrap loading in `.task(id: query)` with a 300 ms sleep at the start as a debounce. A newer query cancels the older task.
- Pass `query` to both `recent` calls. The "To review (n)" count follows the search.
- Filter the "Waiting to upload" section locally by `title` and note.
- While a search is active, empty results read "No snips match “…”."

Export (toolbar `Menu` with `square.and.arrow.up`):
- **Export…** and **Export and delete…** open the same sheet, `ExportSheet`.
- `ExportSheet` contains:
  - A format picker (Markdown folder / CSV).
  - An "Include audio clips" toggle, shown for Markdown only.
  - A scope line, for example "Saved · matching “stoic” · 37 snips (2 still processing are left out)".
  - For Export and delete, a warning in red: "These 37 snips and their clips are deleted from the server after the export is saved."
  - The button reads **Export** or **Export and delete**.
- On confirm:
  1. Run `diple.all(reviewed:query:)`, keep only `isReady`, and remember the ids.
  2. Build the export in a fresh temp folder (`FileManager.temporaryDirectory/diple-export-<uuid>/`). For Markdown with clips, download the clips into `clips/` four at a time, with a progress line "Downloading clips 12 of 37".
  3. Present `.fileExporter`:
     - Markdown uses a `FileDocument` whose `FileWrapper` is the folder, named `Diple snips YYYY-MM-DD`, content type `.folder`.
     - CSV uses a `FileDocument` holding the CSV data, content type `.commaSeparatedText`.
  4. On `.success` with Export and delete, delete the remembered ids one at a time. Each delete rewrites a sidecar, so they run in series. Show "Deleting 12 of 37". Collect failures and report "Exported 37. Deleted 35; 2 could not be deleted: <reason>." Then reload.
  5. On `.failure` or cancel, delete nothing. Remove the temp folder either way.
- Put the work in a small `@MainActor` `ExportJob: ObservableObject` in the app target (`Views/ExportSheet.swift`). It holds the phase text, progress and errors, so the view stays thin.

---

## Step 4. Review screen: note box

**`Views/ReviewView.swift`**
- `@State private var note = ""` and `@State private var noteTouched = false`.
- Below the "Quote text" editor, add a "Note" heading and `TextField("Add a note", text:, axis: .vertical).lineLimit(2...6)`, styled like the quote editor.
- Add a microphone button at the end of the field. It starts the same dictation as Step 5 and appends the result. This is optional; the keyboard's own dictation already works here, so cut it if time is short.
- `apply(_:)` sets `note = fresh.note ?? ""` and `noteTouched = false`.
- `pendingUpdate(reviewed:)` sends `note: noteTouched ? note : nil`. It goes out on **Approve** and **Save**, and with the corrections saved in `commitTextIfNeeded`. So a range move that reloads the snip never drops a typed note: the note is saved in the same request.
- The keyboard's **Done** button already exists and also covers the note field.
- `SnipRow` already shows the note in its caption. No change is needed there.

---

## Step 5. Dictated note after a snip

### Setting

- `AppSettings`: add `dictateNote: Bool = false`, with a `decodeIfPresent` line so older saved settings still load.
- `SettingsView`, Snipping section: add `Toggle("Ask for a note after each snip", isOn:)`.
  - Turning it on requests microphone and speech-recognition permission. If either is refused, switch the toggle back off and show "Allow Microphone and Speech Recognition for Diple in Settings."
  - Footer text: "After the chime, playback pauses and Diple listens. Speak your note; it stops after two seconds of quiet. Press the snip button again to finish early."
- `Info.plist` and `project.yml`: add `NSMicrophoneUsageDescription` ("Diple records a short spoken note after you snip.") and `NSSpeechRecognitionUsageDescription` ("Diple turns your spoken note into text on this phone.").

### When to stop listening (new `DipleCore/DictationEndpointer.swift`, pure and tested)

```swift
public struct DictationEndpointer {
    public init(silence: Double = 2.0, noSpeech: Double = 5.0, maxLength: Double = 30.0)
    public mutating func start(at t: Double)
    public mutating func heard(at t: Double)        // the partial transcript changed
    public func shouldStop(at t: Double) -> Bool
}
```

- `noSpeech` applies before the first word, `silence` after it, and `maxLength` is a hard cap.
- Test every edge.

### Engine (new `Diple/NoteDictation.swift`)

`@MainActor final class NoteDictation: ObservableObject` with `isListening` and `func listen() async -> String?`.

1. Call `Player.pause()` and remember whether it was playing.
2. Set the `AVAudioSession` to `.playAndRecord`, mode `.default`, options `[.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]`, and activate it. In the truck this switches Bluetooth to the hands-free profile, the same as a phone call, so the car's microphone is used.
3. Play a short rising tone. Add `ChimeWAV.listenStart`, a variant of the snip chime.
4. Set up `AVAudioEngine` with an input tap feeding `SFSpeechAudioBufferRecognitionRequest`. Set `shouldReportPartialResults = true`, and set `requiresOnDeviceRecognition = true` when the recognizer supports it.
5. Run a 0.1 s timer that asks the endpointer whether to stop. Each changed partial result calls `heard`.
6. Stop the engine, end the request, take the best final transcription, and trim it. Empty means no note.
7. Play a falling tone, put the session back to `.playback` / `.spokenAudio` as `Player` sets it, and resume if playback was running.
8. Any error at any step goes straight to step 7, returns `nil`, and shows "Couldn't take a note: <reason>". The snip itself is never affected.

`Player.remotePress`: while `isListening`, any press of the snip trigger ends listening early and is not treated as a skip or a snip.

### Holding the upload until the note exists

The snip is on disk before dictation starts, as it is today. It must not upload without its note, and must not be lost if the app dies while listening.

- `PendingSnip`: add `awaitingNote: Bool = false`. Decode it with `decodeIfPresent`.
- `SnipQueue`:
  - `flush` skips items with `awaitingNote` and carries on past them. It must not `break` there.
  - New `setNote(id:note:)` sets `request.note`, clears the flag and saves.
  - `init` clears any leftover `awaitingNote` flags. They only survive a crash mid-dictation, and that snip should still upload without a note.
- `AppModel.snipped`:
  - When `settings.dictateNote` is on, add the snip with `awaitingNote = true`.
  - Then run `let note = await dictation.listen()`, then `queue.setNote`, then `flush()`.
  - When it is off, nothing changes.
- Tests: `flush` skips held items but sends the ones after them; `setNote` releases an item; `init` clears flags.

### Risk to check on the phone first

iOS can refuse to start the microphone when the app is in the background. With the `audio` background mode and audio already playing, switching to `.playAndRecord` normally works. If it fails, the session error comes back at `setActive` or `engine.start()`, the snip uploads without a note, and the failure tone plays.

Add two lines to the truck checklist in the README:

6. With "Ask for a note" on and the phone locked, snip and speak a note. The note shows on the snip in the Snips tab and playback resumes on its own.
7. Same over CarPlay. The car's microphone takes the note, and the audio returns to the car speakers afterwards.

---

## Step 6. Docs

- README "What it does": add search, export (Markdown folder or CSV, optionally with clips), export and delete, notes on the review screen, and the dictated-note option.
- README API block: the `q=` parameter.
- README tested-state table: add rows for the new pieces, marked the same honest way as the existing ones.
- `contracts/openapi.yaml`: `q`. No sidecar schema change: `note` already exists there.

---

## Files touched

| File | Change |
| --- | --- |
| `server/src/api.rs`, `server/src/db.rs` | `q` search, tests |
| `contracts/openapi.yaml` | `q` parameter |
| `ios/Sources/DipleCore/Models.swift` | `createdAt`, `trackStartS`, `itemStartS`; note on detail and update; `awaitingNote` |
| `ios/Sources/DipleCore/DipleClient.swift` | `query`, `all`, clip download |
| `ios/Sources/DipleCore/SnipExport.swift` | new: Markdown, CSV, file names |
| `ios/Sources/DipleCore/DictationEndpointer.swift` | new |
| `ios/Sources/DipleCore/SnipQueue.swift` | held items, `setNote` |
| `ios/Sources/DipleCore/Settings.swift` | `dictateNote` |
| `ios/Sources/DipleCore/ChimeWAV.swift` | listen start and end tones |
| `ios/Sources/Diple/NoteDictation.swift` | new |
| `ios/Sources/Diple/AppModel.swift` | dictation after snip |
| `ios/Sources/Diple/Player.swift` | trigger ends dictation |
| `ios/Sources/Diple/Views/SnipsView.swift` | search, export menu |
| `ios/Sources/Diple/Views/ExportSheet.swift` | new: sheet and `ExportJob` |
| `ios/Sources/Diple/Views/ReviewView.swift` | note box |
| `ios/Sources/Diple/Views/SettingsView.swift` | dictation toggle |
| `ios/Info.plist`, `ios/project.yml` | microphone and speech usage strings |
| `ios/Tests/DipleCoreTests/CoreTests.swift` | tests listed above |
| `README.md` | features, API, checklist |

## What can and cannot be verified here

- Server search, DipleCore formats, the endpointer and the queue: unit tests on Linux.
- SwiftUI screens: compile check in CI (`[build]`).
- Dictation, the background microphone, Bluetooth hands-free and CarPlay: only on the phone and in the truck (checklist items 6 and 7).
- The file exporter saving a folder into Files or iCloud Drive: only on the phone.
