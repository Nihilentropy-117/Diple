use std::path::PathBuf;

use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use uuid::Uuid;

pub const SIDECAR_SCHEMA: u32 = 1;

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    Pending,
    Processing,
    Ready,
    Failed,
}

impl Status {
    pub fn as_str(self) -> &'static str {
        match self {
            Status::Pending => "pending",
            Status::Processing => "processing",
            Status::Ready => "ready",
            Status::Failed => "failed",
        }
    }
}

/// Where the audio came from. Either an Audiobookshelf item (optionally an episode) or a direct path.
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct Source {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub abs_item_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub abs_episode_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct Media {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub episode_title: Option<String>,
}

/// The exact audio file a snip was cut from.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct FileRef {
    /// Library root the file was found under (container path; rewritten on reindex).
    pub root: String,
    /// Path relative to `root`.
    pub rel_path: String,
    pub sha256: String,
    pub size: u64,
    pub duration_s: f64,
    /// Where this file starts on the item's timeline (0 for single-file items).
    pub track_start_s: f64,
    /// Button-press position on this file's timeline.
    pub offset_s: f64,
}

impl FileRef {
    pub fn abs_path(&self) -> PathBuf {
        PathBuf::from(&self.root).join(&self.rel_path)
    }

    pub fn filename(&self) -> String {
        PathBuf::from(&self.rel_path)
            .file_name()
            .map(|f| f.to_string_lossy().into_owned())
            .unwrap_or_default()
    }
}

/// One transcribed word. Times are seconds on the audio file's timeline.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Word {
    pub w: String,
    pub s: f64,
    pub e: f64,
}

/// The transcribed stretch around the press, kept so boundaries can be edited without re-running STT.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Window {
    pub start_s: f64,
    pub end_s: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    /// `subtitles` when the words came from the file's own subtitle track, `phone` when the phone
    /// that made the snip transcribed them. Absent for the server's speech-to-text.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    pub words: Vec<Word>,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Clip {
    /// File name inside the `.snips` folder.
    pub file: String,
    pub duration_s: f64,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Snip {
    pub id: Uuid,
    pub status: Status,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default)]
    pub attempts: u32,
    /// When the button was pressed (client clock) or, failing that, when the server received it.
    #[serde(with = "time::serde::rfc3339")]
    pub created_at: OffsetDateTime,
    #[serde(with = "time::serde::rfc3339")]
    pub updated_at: OffsetDateTime,
    pub source: Source,
    /// Press position on the item's timeline (what the player reports).
    pub position_s: f64,
    /// How much audio before the press the snip aims to capture.
    pub capture_s: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media: Option<Media>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file: Option<FileRef>,
    /// Final boundaries on the file's timeline.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_s: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_s: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window: Option<Window>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub clip: Option<Clip>,
    /// Set once the listener has looked the snip over and kept it.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        with = "time::serde::rfc3339::option"
    )]
    pub reviewed_at: Option<OffsetDateTime>,
    /// True when the listener has corrected the transcript by editing this snip's text.
    /// Cleared when the window is transcribed afresh.
    #[serde(default, skip_serializing_if = "is_false")]
    pub text_edited: bool,
    /// A wider window that has been requested and not transcribed yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_window: Option<Span>,
}

fn is_false(b: &bool) -> bool {
    !*b
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq)]
pub struct Span {
    pub start_s: f64,
    pub end_s: f64,
}

impl Snip {
    /// Copy without the bulky transcript window, for list responses.
    pub fn summary(&self) -> Snip {
        let mut s = self.clone();
        s.window = None;
        s
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct SidecarAudio {
    pub filename: String,
    pub sha256: String,
    pub size: u64,
    pub duration_s: f64,
}

/// One JSON file per audio file: `.snips/<audio filename>.json`.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Sidecar {
    pub schema: u32,
    pub audio: SidecarAudio,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media: Option<Media>,
    pub snips: Vec<Snip>,
}

#[derive(Deserialize, Debug)]
pub struct CreateSnip {
    /// Client-generated id makes retries from the offline queue idempotent.
    #[serde(default)]
    pub id: Option<Uuid>,
    pub source: Source,
    pub position_s: f64,
    #[serde(default, with = "time::serde::rfc3339::option")]
    pub pressed_at: Option<OffsetDateTime>,
    #[serde(default)]
    pub capture_s: Option<f64>,
    #[serde(default)]
    pub note: Option<String>,
    /// Words the client transcribed itself. The server snaps and cuts from these and skips its own
    /// speech-to-text.
    #[serde(default)]
    pub window: Option<ClientWindow>,
}

/// A transcript made on the phone. Times are seconds on the audio file's timeline, as in `Window`.
#[derive(Deserialize, Debug)]
pub struct ClientWindow {
    pub start_s: f64,
    pub end_s: f64,
    #[serde(default)]
    pub language: Option<String>,
    pub words: Vec<Word>,
}

/// `Window::source` for words the phone supplied.
pub const SOURCE_PHONE: &str = "phone";

impl ClientWindow {
    /// The stored form, or why the window cannot be used.
    pub fn into_window(self) -> Result<Window, String> {
        const MAX_SPAN_S: f64 = 1800.0;
        const MAX_WORDS: usize = 20_000;
        let ok = |v: f64| v.is_finite() && v >= 0.0;
        if !ok(self.start_s) || !ok(self.end_s) || self.end_s <= self.start_s {
            return Err("window needs start_s before end_s, both non-negative".into());
        }
        if self.end_s - self.start_s > MAX_SPAN_S {
            return Err(format!("window may span at most {MAX_SPAN_S} seconds"));
        }
        if self.words.len() > MAX_WORDS {
            return Err(format!("window may hold at most {MAX_WORDS} words"));
        }
        if self.words.iter().any(|w| !ok(w.s) || !ok(w.e) || w.e < w.s) {
            return Err("every word needs s and e, non-negative, with s not after e".into());
        }
        let words = self
            .words
            .into_iter()
            .filter_map(|w| {
                let text = w.w.trim().to_string();
                (!text.is_empty()).then_some(Word { w: text, s: w.s, e: w.e })
            })
            .collect();
        Ok(Window {
            start_s: self.start_s,
            end_s: self.end_s,
            language: self.language.filter(|l| !l.trim().is_empty()),
            source: Some(SOURCE_PHONE.to_string()),
            words,
        })
    }
}

#[derive(Deserialize, Debug, Default)]
pub struct UpdateSnip {
    /// `null` clears the note; absent leaves it alone.
    #[serde(default, deserialize_with = "double_option")]
    pub note: Option<Option<String>>,
    #[serde(default)]
    pub start_s: Option<f64>,
    #[serde(default)]
    pub end_s: Option<f64>,
    /// Corrected quote text. Rewrites the transcript words inside the snip; the clip is left alone.
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub reviewed: Option<bool>,
}

/// Ask for more transcript on either side. The whole wider window is transcribed afresh.
#[derive(Deserialize, Debug, Default)]
pub struct ExtendSnip {
    #[serde(default)]
    pub before_s: Option<f64>,
    #[serde(default)]
    pub after_s: Option<f64>,
}

fn double_option<'de, D, T>(d: D) -> Result<Option<Option<T>>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Deserialize<'de>,
{
    Option::<T>::deserialize(d).map(Some)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn create(json: &str) -> CreateSnip {
        serde_json::from_str(json).unwrap()
    }

    #[test]
    fn phone_window_is_kept_and_marked() {
        let body = create(
            r#"{"source":{"abs_item_id":"li_1"},"position_s":100,
                "window":{"start_s":25,"end_s":115,"language":"en",
                          "words":[{"w":" Hello","s":26.0,"e":26.4},{"w":"  ","s":26.4,"e":26.5},{"w":"there.","s":26.5,"e":27.0}]}}"#,
        );
        let w = body.window.unwrap().into_window().unwrap();
        assert_eq!(w.source.as_deref(), Some(SOURCE_PHONE));
        assert_eq!(w.language.as_deref(), Some("en"));
        assert_eq!((w.start_s, w.end_s), (25.0, 115.0));
        let words: Vec<&str> = w.words.iter().map(|x| x.w.as_str()).collect();
        assert_eq!(words, ["Hello", "there."]);
    }

    #[test]
    fn a_request_without_a_window_still_parses() {
        assert!(create(r#"{"source":{"abs_item_id":"li_1"},"position_s":100}"#).window.is_none());
    }

    #[test]
    fn bad_phone_windows_are_refused() {
        for window in [
            r#"{"start_s":50,"end_s":40,"words":[]}"#,
            r#"{"start_s":-1,"end_s":40,"words":[]}"#,
            r#"{"start_s":0,"end_s":4000,"words":[]}"#,
            r#"{"start_s":0,"end_s":40,"words":[{"w":"a","s":3,"e":2}]}"#,
            r#"{"start_s":0,"end_s":40,"words":[{"w":"a","s":-3,"e":2}]}"#,
        ] {
            let body = create(&format!(
                r#"{{"source":{{"abs_item_id":"li_1"}},"position_s":100,"window":{window}}}"#
            ));
            assert!(body.window.unwrap().into_window().is_err(), "{window}");
        }
    }
}
