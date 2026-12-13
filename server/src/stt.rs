//! Client for the STT worker.

use std::{path::Path, time::Duration};

use anyhow::{Context, Result, bail};
use serde::Deserialize;

use crate::config::Config;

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
    pub words: Vec<SttWord>,
}

/// Transcribe a WAV file. Word times in the result are relative to the start of that file.
pub async fn transcribe(cfg: &Config, http: &reqwest::Client, wav: &Path) -> Result<SttResult> {
    let bytes = tokio::fs::read(wav).await.context("read extracted audio")?;
    let part = reqwest::multipart::Part::bytes(bytes)
        .file_name("window.wav")
        .mime_str("audio/wav")?;
    let mut form = reqwest::multipart::Form::new().part("file", part);
    if let Some(lang) = &cfg.stt_language {
        form = form.text("language", lang.clone());
    }
    let resp = http
        .post(format!("{}/transcribe", cfg.stt_url))
        .timeout(Duration::from_secs(cfg.stt_timeout_s))
        .multipart(form)
        .send()
        .await
        .with_context(|| format!("reach STT worker at {}", cfg.stt_url))?;
    let status = resp.status();
    if !status.is_success() {
        let body = resp.text().await.unwrap_or_default();
        bail!(
            "STT worker returned {status}: {}",
            body.chars().take(300).collect::<String>()
        );
    }
    resp.json().await.context("parse STT response")
}
