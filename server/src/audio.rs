//! ffmpeg / ffprobe wrappers and file hashing.

use std::path::Path;

use anyhow::{Context, Result, bail};
use sha2::{Digest, Sha256};
use tokio::process::Command;

use crate::config::SeekMode;

/// Formats whose seeks are estimated from bitrate. Decoding from the start is the only exact way in.
fn lacks_seek_index(path: &Path) -> bool {
    matches!(
        path.extension()
            .and_then(|e| e.to_str())
            .map(|e| e.to_ascii_lowercase())
            .as_deref(),
        Some("mp3" | "aac" | "mp2" | "ac3")
    )
}

pub fn exact_seek(path: &Path, mode: SeekMode) -> bool {
    match mode {
        SeekMode::Always => true,
        SeekMode::Never => false,
        SeekMode::Auto => lacks_seek_index(path),
    }
}

pub async fn probe_duration(path: &Path) -> Result<f64> {
    let out = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=nw=1:nk=1",
        ])
        .arg(path)
        .output()
        .await
        .context("run ffprobe")?;
    if !out.status.success() {
        bail!(
            "ffprobe failed: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    let s = String::from_utf8_lossy(&out.stdout);
    s.trim()
        .parse::<f64>()
        .with_context(|| format!("ffprobe gave no duration for {}", path.display()))
}

fn base(src: &Path, start: f64, dur: f64, exact: bool) -> Command {
    let mut c = Command::new("ffmpeg");
    c.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-y"]);
    let ss = format!("{start:.3}");
    if exact {
        c.arg("-i").arg(src).args(["-ss", &ss]);
    } else {
        c.args(["-ss", &ss]).arg("-i").arg(src);
    }
    c.args(["-t", &format!("{dur:.3}"), "-vn", "-map", "0:a:0"]);
    c
}

async fn run(mut c: Command, what: &str) -> Result<()> {
    let out = c
        .output()
        .await
        .with_context(|| format!("run ffmpeg ({what})"))?;
    if !out.status.success() {
        bail!(
            "ffmpeg {what} failed: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(())
}

/// 16 kHz mono WAV of `[start, start + dur]`, the format Whisper wants.
pub async fn extract_wav(src: &Path, start: f64, dur: f64, out: &Path, exact: bool) -> Result<()> {
    let mut c = base(src, start, dur, exact);
    c.args(["-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-f", "wav"])
        .arg(out);
    run(c, "extract").await
}

/// AAC clip of `[start, start + dur]`. Written to a temp name, then renamed into place.
pub async fn cut_clip(
    src: &Path,
    start: f64,
    dur: f64,
    out: &Path,
    exact: bool,
    bitrate: &str,
) -> Result<()> {
    let tmp = out.with_extension("m4a.part");
    let mut c = base(src, start, dur, exact);
    c.args([
        "-c:a",
        "aac",
        "-b:a",
        bitrate,
        "-movflags",
        "+faststart",
        "-f",
        "mp4",
    ])
    .arg(&tmp);
    if let Err(e) = run(c, "cut").await {
        let _ = tokio::fs::remove_file(&tmp).await;
        return Err(e);
    }
    tokio::fs::rename(&tmp, out)
        .await
        .context("move clip into place")?;
    Ok(())
}

pub fn sha256_file(path: &Path) -> Result<String> {
    use std::io::Read;
    let mut f = std::fs::File::open(path).with_context(|| format!("open {}", path.display()))?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(hex::encode(h.finalize()))
}
