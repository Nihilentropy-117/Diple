use std::{env, path::PathBuf};

use anyhow::{Context, Result, bail};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SidecarMode {
    /// `.snips/` folder next to each audio file (hidden from Audiobookshelf's scanner).
    Beside,
    /// Mirror of the library tree under `<data>/sidecars/`. Use when the library is mounted read-only.
    Central,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SeekMode {
    /// Decode-from-start for formats without a seek index (mp3), fast seek otherwise.
    Auto,
    Always,
    Never,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SttBackend {
    /// The bundled Whisper worker at `DIPLE_STT_URL`.
    Local,
    /// Any OpenAI-compatible `/audio/transcriptions` endpoint at `DIPLE_STT_API_BASE`.
    Hosted,
}

/// Where one kind of transcription job goes. Snips and whole-file jobs each have their own, so
/// snips can use a fast paid model while long jobs grind through a local one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SttProfile {
    pub backend: SttBackend,
    /// Hosted: the provider's model id (required). Local: a Whisper model name, or `None` for the
    /// worker's own default.
    pub model: Option<String>,
}

impl SttProfile {
    /// `purpose` is `SNIP` or `FILE`: reads `DIPLE_STT_<purpose>_BACKEND` and `..._MODEL`.
    fn from_env(purpose: &str, hosted_ready: bool) -> Result<Self> {
        let key = format!("DIPLE_STT_{purpose}_BACKEND");
        let backend = match var(&key).as_deref() {
            None | Some("local") => SttBackend::Local,
            Some("hosted") => SttBackend::Hosted,
            Some(o) => bail!("{key}={o}: expected local or hosted"),
        };
        let model = var(&format!("DIPLE_STT_{purpose}_MODEL"));
        if backend == SttBackend::Hosted {
            if model.is_none() {
                bail!("{key}=hosted needs DIPLE_STT_{purpose}_MODEL");
            }
            if !hosted_ready {
                bail!("{key}=hosted needs DIPLE_STT_API_KEY");
            }
        }
        Ok(SttProfile { backend, model })
    }
}

#[derive(Clone, Debug)]
pub struct Config {
    pub listen: String,
    pub data_dir: PathBuf,
    pub library_roots: Vec<PathBuf>,
    pub sidecar_mode: SidecarMode,
    pub token: Option<String>,

    pub abs_url: Option<String>,
    pub abs_token: Option<String>,
    /// (Audiobookshelf path prefix, local path prefix)
    pub path_map: Vec<(String, String)>,

    pub stt_url: String,
    pub stt_api_base: String,
    pub stt_api_key: Option<String>,
    /// Transcription of the short window around a snip.
    pub stt_snip: SttProfile,
    /// Transcription of whole files. Nothing uses it yet; it is parsed so the setting is checked now.
    pub stt_file: SttProfile,
    pub stt_timeout_s: u64,
    pub stt_language: Option<String>,

    pub capture_s: f64,
    pub lookback_extra_s: f64,
    pub lookahead_s: f64,
    pub seek_mode: SeekMode,
    pub clip_bitrate: String,

    pub max_attempts: u32,
    pub retry_interval_s: u64,
}

fn var(name: &str) -> Option<String> {
    env::var(name)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

fn num<T: std::str::FromStr>(name: &str, default: T) -> Result<T>
where
    T::Err: std::fmt::Display,
{
    match var(name) {
        None => Ok(default),
        Some(v) => v.parse().map_err(|e| anyhow::anyhow!("{name}={v}: {e}")),
    }
}

impl Config {
    pub fn from_env() -> Result<Self> {
        let roots: Vec<PathBuf> = var("DIPLE_LIBRARY_ROOTS")
            .context("DIPLE_LIBRARY_ROOTS is required (comma-separated library folders)")?
            .split(',')
            .map(|s| PathBuf::from(s.trim()))
            .filter(|p| !p.as_os_str().is_empty())
            .collect();
        if roots.is_empty() {
            bail!("DIPLE_LIBRARY_ROOTS lists no folders");
        }
        let mut library_roots = Vec::new();
        for r in roots {
            let c = r
                .canonicalize()
                .with_context(|| format!("library root {} is not readable", r.display()))?;
            library_roots.push(c);
        }

        let sidecar_mode = match var("DIPLE_SIDECAR_MODE").as_deref() {
            None | Some("beside") => SidecarMode::Beside,
            Some("central") => SidecarMode::Central,
            Some(o) => bail!("DIPLE_SIDECAR_MODE={o}: expected beside or central"),
        };
        let seek_mode = match var("DIPLE_ACCURATE_SEEK").as_deref() {
            None | Some("auto") => SeekMode::Auto,
            Some("always") => SeekMode::Always,
            Some("never") => SeekMode::Never,
            Some(o) => bail!("DIPLE_ACCURATE_SEEK={o}: expected auto, always or never"),
        };

        let mut path_map = Vec::new();
        if let Some(m) = var("DIPLE_PATH_MAP") {
            for pair in m.split(',') {
                let (a, b) = pair.split_once('=').with_context(|| {
                    format!("DIPLE_PATH_MAP entry '{pair}' is not abs_prefix=local_prefix")
                })?;
                path_map.push((a.trim().to_string(), b.trim().to_string()));
            }
            // Longest Audiobookshelf prefix wins.
            path_map.sort_by_key(|(a, _)| std::cmp::Reverse(a.len()));
        }

        let stt_api_key = var("DIPLE_STT_API_KEY");
        let stt_snip = SttProfile::from_env("SNIP", stt_api_key.is_some())?;
        let stt_file = SttProfile::from_env("FILE", stt_api_key.is_some())?;

        Ok(Config {
            listen: var("DIPLE_LISTEN").unwrap_or_else(|| "0.0.0.0:8787".into()),
            data_dir: PathBuf::from(var("DIPLE_DATA_DIR").unwrap_or_else(|| "/data".into())),
            library_roots,
            sidecar_mode,
            token: var("DIPLE_TOKEN"),
            abs_url: var("DIPLE_ABS_URL").map(|u| u.trim_end_matches('/').to_string()),
            abs_token: var("DIPLE_ABS_TOKEN"),
            path_map,
            stt_url: var("DIPLE_STT_URL")
                .unwrap_or_else(|| "http://stt:8000".into())
                .trim_end_matches('/')
                .to_string(),
            stt_api_base: var("DIPLE_STT_API_BASE")
                .unwrap_or_else(|| "https://openrouter.ai/api/v1".into())
                .trim_end_matches('/')
                .to_string(),
            stt_api_key,
            stt_snip,
            stt_file,
            stt_timeout_s: num("DIPLE_STT_TIMEOUT_S", 900)?,
            stt_language: var("DIPLE_STT_LANGUAGE"),
            capture_s: num("DIPLE_CAPTURE_S", 45.0)?,
            lookback_extra_s: num("DIPLE_LOOKBACK_EXTRA_S", 30.0)?,
            lookahead_s: num("DIPLE_LOOKAHEAD_S", 15.0)?,
            seek_mode,
            clip_bitrate: var("DIPLE_CLIP_BITRATE").unwrap_or_else(|| "96k".into()),
            max_attempts: num("DIPLE_MAX_ATTEMPTS", 10)?,
            retry_interval_s: num("DIPLE_RETRY_INTERVAL_S", 300)?,
        })
    }

    pub fn db_path(&self) -> PathBuf {
        self.data_dir.join("diple.db")
    }

    /// Window audio cut on demand for the review screen. Safe to delete at any time.
    pub fn cache_dir(&self) -> PathBuf {
        self.data_dir.join("cache")
    }

    pub fn tmp_dir(&self) -> PathBuf {
        self.data_dir.join("tmp")
    }
}
