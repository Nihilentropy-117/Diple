//! Words from a subtitle track embedded in the audio file (an M4B with `mov_text`, made from an
//! SRT or VTT), used in place of speech-to-text when the file carries one.

use std::path::Path;

use anyhow::{Context, Result};

use crate::{audio, config::Config, model::Word};

#[derive(Debug, Clone, PartialEq)]
pub struct Cue {
    pub start: f64,
    pub end: f64,
    pub text: String,
}

/// `00:01:02,345` or `00:01:02.345`, hours optional.
fn timestamp(s: &str) -> Option<f64> {
    let mut secs = 0.0;
    let parts: Vec<&str> = s.trim().split(':').collect();
    if !(2..=3).contains(&parts.len()) {
        return None;
    }
    for p in parts {
        secs = secs * 60.0 + p.replace(',', ".").parse::<f64>().ok()?;
    }
    Some(secs)
}

/// Drop markup: `<i>`, `<font color=..>`, and ASS overrides such as `{\an8}`.
fn plain(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut closer = None;
    for c in line.chars() {
        match (closer, c) {
            (Some(end), c) if c == end => closer = None,
            (Some(_), _) => {}
            (None, '<') => closer = Some('>'),
            (None, '{') => closer = Some('}'),
            (None, c) => out.push(c),
        }
    }
    out
}

pub fn parse_srt(srt: &str) -> Vec<Cue> {
    let mut cues: Vec<Cue> = Vec::new();
    let mut open = false; // inside a cue, reading its text lines
    for line in srt.lines() {
        let line = line.trim_end_matches('\r');
        if let Some((a, b)) = line.split_once("-->") {
            // Anything after the end time is cue settings.
            let b = b.split_whitespace().next().unwrap_or("");
            if let (Some(start), Some(end)) = (timestamp(a), timestamp(b)) {
                cues.push(Cue { start, end, text: String::new() });
                open = true;
                continue;
            }
        }
        if line.trim().is_empty() {
            open = false;
        } else if open {
            let cue = cues.last_mut().expect("open implies a cue");
            let text = plain(line);
            let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
            if !text.is_empty() {
                if !cue.text.is_empty() {
                    cue.text.push(' ');
                }
                cue.text.push_str(&text);
            }
        }
    }
    cues.retain(|c| !c.text.is_empty() && c.end > c.start);
    cues.sort_by(|a, b| a.start.total_cmp(&b.start));
    cues
}

/// Words whose middle falls inside `[start, end]`. A cue only times its first and last word, so
/// the ones between are spread across it by length. Cue edges, where sentences mostly end, are exact.
pub fn words_between(cues: &[Cue], start: f64, end: f64) -> Vec<Word> {
    let round3 = |v: f64| (v * 1000.0).round() / 1000.0;
    let mut out = Vec::new();
    for cue in cues.iter().filter(|c| c.end > start && c.start < end) {
        let tokens: Vec<&str> = cue.text.split_whitespace().collect();
        let weight = |t: &str| t.chars().count() as f64 + 1.0;
        let total: f64 = tokens.iter().map(|t| weight(t)).sum();
        let span = cue.end - cue.start;
        let mut at = cue.start;
        for t in tokens {
            let next = at + span * weight(t) / total;
            if (start..=end).contains(&((at + next) / 2.0)) {
                out.push(Word { w: t.to_string(), s: round3(at), e: round3(next) });
            }
            at = next;
        }
    }
    out
}

/// The words of `[start, end]` from the file's subtitle track, with the track's language.
/// `None` when the file has no text subtitle track. The track is read out once per file and kept
/// in the cache folder under the file's hash.
pub async fn words(
    cfg: &Config,
    src: &Path,
    sha256: &str,
    start: f64,
    end: f64,
) -> Result<Option<(Vec<Word>, Option<String>)>> {
    let Some(track) = audio::subtitle_track(src, cfg.stt_language.as_deref()).await? else {
        return Ok(None);
    };
    let dir = cfg.cache_dir();
    tokio::fs::create_dir_all(&dir).await?;
    let cached = dir.join(format!("subs-{sha256}-{}.srt", track.index));
    if !cached.is_file() {
        audio::extract_srt(src, track.index, &cached).await?;
    }
    let srt = tokio::fs::read_to_string(&cached)
        .await
        .with_context(|| format!("read {}", cached.display()))?;
    Ok(Some((words_between(&parse_srt(&srt), start, end), track.language)))
}

#[cfg(test)]
mod tests {
    use super::*;

    const SRT: &str = "1\r\n00:00:01,000 --> 00:00:04,000\r\n<i>Hello there,</i> my friend.\r\n\
        {\\an8}This is line two.\r\n\r\n2\r\n00:00:05,500 --> 00:00:08,000 align:start\r\nAnother cue here!\r\n\r\n\
        3\n01:00:00.000 --> 01:00:01.000\n\n4\n00:00:09,000 --> 00:00:10,000\n12\n";

    #[test]
    fn parses_cues_and_strips_markup() {
        let cues = parse_srt(SRT);
        assert_eq!(cues.len(), 3, "{cues:?}"); // the empty cue is dropped
        assert_eq!(cues[0].text, "Hello there, my friend. This is line two.");
        assert_eq!((cues[1].start, cues[1].end), (5.5, 8.0));
        assert_eq!(cues[2].text, "12"); // a number as cue text is not mistaken for a counter
    }

    #[test]
    fn words_fill_the_cue_and_respect_the_window() {
        let cues = parse_srt(SRT);
        let all = words_between(&cues, 0.0, 100.0);
        assert_eq!(all.len(), 12);
        assert_eq!((all[0].w.as_str(), all[0].s), ("Hello", 1.0));
        assert_eq!((all[7].w.as_str(), all[7].e), ("two.", 4.0));
        assert!(all.windows(2).all(|p| p[0].e <= p[1].s + 1e-9));
        assert_eq!(all[8].s, 5.5);

        // A window that starts inside the first cue keeps only the words that fall in it.
        let late = words_between(&cues, 3.0, 6.5);
        assert_eq!(late.first().unwrap().w, "is");
        assert_eq!(late.last().unwrap().w, "Another");
    }
}
