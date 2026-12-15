//! Speech-to-text clients: the bundled Whisper worker, or any OpenAI-compatible hosted endpoint.

use std::{fmt, path::Path, time::Duration};

use anyhow::{Context, Result, bail};
use reqwest::StatusCode;
use serde::Deserialize;

use crate::{
    audio,
    config::{Config, SttBackend, SttProfile},
};

/// A failure that trying again cannot fix: a bad key, an unknown model, a model without word
/// times. The pipeline does not retry these on its own.
#[derive(Debug)]
pub struct Permanent(pub String);

impl fmt::Display for Permanent {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Permanent {}

#[derive(Debug)]
pub struct SttWord {
    pub word: String,
    pub start: f64,
    pub end: f64,
}

#[derive(Debug)]
pub struct SttResult {
    pub language: Option<String>,
    pub words: Vec<SttWord>,
}

// What providers actually send: any field may be missing or null.
#[derive(Deserialize)]
struct RawWord {
    word: Option<String>,
    start: Option<f64>,
    end: Option<f64>,
}

#[derive(Deserialize)]
struct RawResult {
    language: Option<String>,
    text: Option<String>,
    words: Option<Vec<RawWord>>,
}

struct Upload {
    bytes: Vec<u8>,
    name: &'static str,
    mime: &'static str,
}

/// Hosted endpoints cap upload size, commonly near 25 MB, and a 20-minute window is 38 MB of WAV.
/// Send FLAC, which is lossless, and fall back to MP3 when even that is too large.
async fn hosted_upload(cfg: &Config, wav: &Path) -> Result<Upload> {
    let max = cfg.stt_upload_max_mb.saturating_mul(1024 * 1024);
    for (ext, mime, lossy) in [("flac", "audio/flac", false), ("mp3", "audio/mpeg", true)] {
        let out = wav.with_extension(ext);
        let encoded = audio::compress(wav, &out, lossy).await;
        let bytes = match encoded {
            Ok(()) => tokio::fs::read(&out).await.context("read compressed audio"),
            Err(e) => Err(e),
        };
        let _ = tokio::fs::remove_file(&out).await;
        let bytes = bytes?;
        if bytes.len() as u64 <= max {
            let name = if lossy { "window.mp3" } else { "window.flac" };
            return Ok(Upload { bytes, name, mime });
        }
    }
    Err(Permanent(format!(
        "the audio window is over the {} MB upload limit (DIPLE_STT_UPLOAD_MAX_MB) even as MP3",
        cfg.stt_upload_max_mb
    ))
    .into())
}

/// Statuses that mean the request itself is wrong, so the same request will fail again.
/// The local worker answers 422 for anything that went wrong while transcribing, which may pass.
fn is_permanent(backend: SttBackend, status: StatusCode) -> bool {
    match backend {
        SttBackend::Local => status == StatusCode::BAD_REQUEST,
        SttBackend::Hosted => matches!(status.as_u16(), 400 | 401 | 403 | 404 | 413 | 415 | 422),
    }
}

/// Transcribe a WAV file. Word times in the result are relative to the start of that file.
pub async fn transcribe(
    cfg: &Config,
    http: &reqwest::Client,
    profile: &SttProfile,
    wav: &Path,
) -> Result<SttResult> {
    let upload = match profile.backend {
        SttBackend::Local => Upload {
            bytes: tokio::fs::read(wav).await.context("read extracted audio")?,
            name: "window.wav",
            mime: "audio/wav",
        },
        SttBackend::Hosted => hosted_upload(cfg, wav).await?,
    };
    let part = reqwest::multipart::Part::bytes(upload.bytes)
        .file_name(upload.name)
        .mime_str(upload.mime)?;
    let mut form = reqwest::multipart::Form::new().part("file", part);
    if let Some(lang) = &cfg.stt_language {
        form = form.text("language", lang.clone());
    }
    if let Some(model) = &profile.model {
        form = form.text("model", model.clone());
    }

    let (what, req) = match profile.backend {
        SttBackend::Local => (
            format!("STT worker at {}", cfg.stt_url),
            http.post(format!("{}/transcribe", cfg.stt_url)),
        ),
        SttBackend::Hosted => {
            // Snapping to sentences needs a time for every word, which only this format carries.
            form = form
                .text("response_format", "verbose_json")
                .text("timestamp_granularities[]", "word");
            let key = cfg
                .stt_api_key
                .as_deref()
                .context("DIPLE_STT_API_KEY is not set")?;
            (
                format!("hosted STT at {}", cfg.stt_api_base),
                http.post(format!("{}/audio/transcriptions", cfg.stt_api_base))
                    .bearer_auth(key),
            )
        }
    };

    let resp = req
        .timeout(Duration::from_secs(cfg.stt_timeout_s))
        .multipart(form)
        .send()
        .await
        .with_context(|| format!("reach {what}"))?;
    let status = resp.status();
    let body = resp.text().await.unwrap_or_default();
    if !status.is_success() {
        let msg = format!(
            "{what} returned {status}: {}",
            body.chars().take(300).collect::<String>()
        );
        if is_permanent(profile.backend, status) {
            return Err(Permanent(msg).into());
        }
        bail!(msg);
    }
    parse(&body, profile).with_context(|| format!("parse response from {what}"))
}

fn parse(body: &str, profile: &SttProfile) -> Result<SttResult> {
    let raw: RawResult = serde_json::from_str(body)?;
    // A word without both times cannot be placed, so it counts as not having been timed at all.
    let mut words: Vec<SttWord> = raw
        .words
        .unwrap_or_default()
        .into_iter()
        .filter_map(|w| {
            Some(SttWord {
                word: w.word?,
                start: w.start?,
                end: w.end?,
            })
        })
        .collect();
    let text = raw.text.filter(|t| !t.trim().is_empty());
    if profile.backend == SttBackend::Hosted {
        let model = profile.model.as_deref().unwrap_or("?");
        if let Some(text) = &text {
            if words.is_empty() {
                return Err(Permanent(format!(
                    "model {model} returned text but no word timestamps; pick a model that supports them"
                ))
                .into());
            }
            if !words.iter().any(|w| punctuated(&w.word)) && punctuated_anywhere(text) {
                restore_punctuation(&mut words, text);
            }
        }
        if words.len() >= 30 && !words.iter().any(|w| punctuated(&w.word)) {
            tracing::warn!(
                "model {model} returned no punctuation; snips will be cut at pauses instead of sentences"
            );
        }
    }
    Ok(SttResult {
        language: raw.language,
        words,
    })
}

const CLOSERS: [char; 6] = ['"', '\'', '\u{201d}', '\u{2019}', ')', ']'];

fn punctuated(word: &str) -> bool {
    word.trim_end_matches(CLOSERS)
        .ends_with(['.', '!', '?', ',', ';', ':', '\u{2026}'])
}

fn punctuated_anywhere(text: &str) -> bool {
    text.split_whitespace().any(punctuated)
}

fn letters(s: &str) -> String {
    s.chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}

/// Some models (OpenAI's whisper-1 among them) punctuate `text` but strip punctuation from the
/// timed words, and sentence snapping reads it off the words. Walk both in step and give each
/// word the spelling `text` has for it. Words that cannot be matched keep what they had.
fn restore_punctuation(words: &mut [SttWord], text: &str) {
    const LOOKAHEAD: usize = 6;
    let tokens: Vec<&str> = text.split_whitespace().collect();
    let (mut i, mut j) = (0, 0);
    while i < words.len() && j < tokens.len() {
        let w = letters(&words[i].word);
        let found = (j..tokens.len().min(j + LOOKAHEAD)).find_map(|k| {
            let t = letters(tokens[k]);
            if w.is_empty() || t.is_empty() {
                return None;
            }
            if t == w {
                return Some((k, 1));
            }
            // One token of text can be several timed words: "well-known" is "well", "known".
            if t.starts_with(&w) {
                let (mut acc, mut n) = (w.clone(), 1);
                while acc.len() < t.len() && i + n < words.len() {
                    acc.push_str(&letters(&words[i + n].word));
                    n += 1;
                }
                if acc == t {
                    return Some((k, n));
                }
            }
            None
        });
        match found {
            Some((k, 1)) => {
                words[i].word = tokens[k].to_string();
                i += 1;
                j = k + 1;
            }
            Some((k, n)) => {
                let tail = tokens[k].trim_end_matches(|c: char| !c.is_alphanumeric());
                words[i + n - 1].word.push_str(&tokens[k][tail.len()..]);
                i += n;
                j = k + 1;
            }
            None => i += 1,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hosted() -> SttProfile {
        SttProfile {
            backend: SttBackend::Hosted,
            model: Some("microsoft/mai-transcribe-2.5".into()),
        }
    }

    #[test]
    fn parses_openai_verbose_json() {
        let body = r#"{"task":"transcribe","language":"en","duration":6.4,"text":"Hello there.",
            "words":[{"word":"Hello","start":0.0,"end":0.4,"speaker":0},{"word":"there.","start":0.5,"end":0.9}],
            "usage":{"seconds":6.4,"cost":0.000178}}"#;
        let r = parse(body, &hosted()).unwrap();
        assert_eq!(r.language.as_deref(), Some("en"));
        assert_eq!(r.words.len(), 2);
        assert_eq!(r.words[1].word, "there.");
        assert_eq!(r.words[1].end, 0.9);
    }

    #[test]
    fn hosted_text_without_word_times_is_an_error() {
        let err = parse(r#"{"text":"Hello there."}"#, &hosted()).unwrap_err();
        assert!(err.to_string().contains("no word timestamps"), "{err}");
    }

    #[test]
    fn null_words_and_null_times_read_as_no_word_timestamps() {
        for body in [
            r#"{"text":"Hello there.","words":null}"#,
            r#"{"text":"Hello there.","words":[{"word":"Hello","start":null,"end":null}]}"#,
        ] {
            let err = parse(body, &hosted()).unwrap_err();
            assert!(err.to_string().contains("no word timestamps"), "{err}");
        }
        // One untimed word among timed ones is dropped, not fatal.
        let body = r#"{"text":"Hello there.","words":[{"word":"Hello","start":0.0,"end":0.4},
            {"word":"there.","start":null,"end":0.9}]}"#;
        assert_eq!(parse(body, &hosted()).unwrap().words.len(), 1);
    }

    #[test]
    fn permanent_failures_are_recognisable_through_context() {
        let err = parse(r#"{"text":"Hello there."}"#, &hosted())
            .context("parse response from hosted STT")
            .context("transcribe")
            .unwrap_err();
        assert!(err.downcast_ref::<Permanent>().is_some());
        assert!(anyhow::anyhow!("worker is down").downcast_ref::<Permanent>().is_none());

        use SttBackend::{Hosted, Local};
        assert!(is_permanent(Hosted, StatusCode::UNAUTHORIZED));
        assert!(is_permanent(Hosted, StatusCode::PAYLOAD_TOO_LARGE));
        assert!(!is_permanent(Hosted, StatusCode::TOO_MANY_REQUESTS));
        assert!(!is_permanent(Hosted, StatusCode::BAD_GATEWAY));
        assert!(is_permanent(Local, StatusCode::BAD_REQUEST));
        assert!(!is_permanent(Local, StatusCode::UNPROCESSABLE_ENTITY));
    }

    #[test]
    fn punctuation_is_restored_from_text() {
        // whisper-1 style: punctuated text, bare words.
        let body = r#"{"text":"Well, hello there. It's a well-known fact, isn't it? Yes.",
            "words":[{"word":"Well","start":0.0,"end":0.2},{"word":"hello","start":0.3,"end":0.5},
            {"word":"there","start":0.6,"end":0.8},{"word":"It's","start":1.0,"end":1.2},
            {"word":"a","start":1.3,"end":1.4},{"word":"well","start":1.5,"end":1.6},
            {"word":"known","start":1.7,"end":1.9},{"word":"fact","start":2.0,"end":2.2},
            {"word":"isn't","start":2.3,"end":2.5},{"word":"it","start":2.6,"end":2.7},
            {"word":"Yes","start":3.0,"end":3.2}]}"#;
        let r = parse(body, &hosted()).unwrap();
        let got: Vec<&str> = r.words.iter().map(|w| w.word.as_str()).collect();
        assert_eq!(
            got,
            ["Well,", "hello", "there.", "It's", "a", "well", "known", "fact,", "isn't", "it?", "Yes."]
        );
        assert_eq!(r.words[2].end, 0.8);
    }

    #[test]
    fn restoring_punctuation_survives_a_mismatch() {
        // The text has a word the timed list lacks, and the list has one the text lacks.
        let mut words: Vec<SttWord> = ["one", "two", "extra", "four", "five"]
            .iter()
            .enumerate()
            .map(|(i, w)| SttWord { word: w.to_string(), start: i as f64, end: i as f64 + 0.5 })
            .collect();
        restore_punctuation(&mut words, "One, two. Three four! Five.");
        let got: Vec<&str> = words.iter().map(|w| w.word.as_str()).collect();
        assert_eq!(got, ["One,", "two.", "extra", "four!", "Five."]);
    }

    #[test]
    fn silence_is_not_an_error() {
        assert!(parse(r#"{"text":"","words":[]}"#, &hosted()).unwrap().words.is_empty());
        let local = SttProfile { backend: SttBackend::Local, model: None };
        assert!(parse(r#"{"language":"en","words":[]}"#, &local).unwrap().words.is_empty());
    }
}
