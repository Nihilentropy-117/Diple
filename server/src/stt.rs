//! Speech-to-text clients: the bundled Whisper worker, or any OpenAI-compatible hosted endpoint.

use std::{path::Path, time::Duration};

use anyhow::{Context, Result, bail};
use serde::Deserialize;

use crate::config::{Config, SttBackend, SttProfile};

#[derive(Deserialize, Debug)]
pub struct SttWord {
    pub word: String,
    pub start: f64,
    pub end: f64,
}

#[derive(Deserialize, Debug)]
pub struct SttResult {
    #[serde(default)]
    pub language: Option<String>,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub words: Vec<SttWord>,
}

/// Transcribe a WAV file. Word times in the result are relative to the start of that file.
pub async fn transcribe(
    cfg: &Config,
    http: &reqwest::Client,
    profile: &SttProfile,
    wav: &Path,
) -> Result<SttResult> {
    let bytes = tokio::fs::read(wav).await.context("read extracted audio")?;
    let part = reqwest::multipart::Part::bytes(bytes)
        .file_name("window.wav")
        .mime_str("audio/wav")?;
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
        bail!(
            "{what} returned {status}: {}",
            body.chars().take(300).collect::<String>()
        );
    }
    parse(&body, profile).with_context(|| format!("parse response from {what}"))
}

fn parse(body: &str, profile: &SttProfile) -> Result<SttResult> {
    let result: SttResult = serde_json::from_str(body)?;
    let heard_text = result.text.as_deref().is_some_and(|t| !t.trim().is_empty());
    if profile.backend == SttBackend::Hosted && result.words.is_empty() && heard_text {
        bail!(
            "model {} returned text but no word timestamps; pick a model that supports them",
            profile.model.as_deref().unwrap_or("?")
        );
    }
    Ok(result)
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
    fn silence_is_not_an_error() {
        assert!(parse(r#"{"text":"","words":[]}"#, &hosted()).unwrap().words.is_empty());
        let local = SttProfile { backend: SttBackend::Local, model: None };
        assert!(parse(r#"{"language":"en","words":[]}"#, &local).unwrap().words.is_empty());
    }
}
