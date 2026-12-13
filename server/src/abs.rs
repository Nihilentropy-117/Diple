//! Audiobookshelf lookups: which file on disk holds a given position of a given item.

use anyhow::{Context, Result, anyhow, bail};
use serde_json::Value;

use crate::{config::Config, model::Media};

#[derive(Debug, Clone, PartialEq)]
pub struct Located {
    /// Path as this container sees it (after DIPLE_PATH_MAP).
    pub path: String,
    pub track_start_s: f64,
    pub offset_s: f64,
    pub media: Media,
}

pub fn map_path(cfg: &Config, abs_path: &str) -> String {
    for (from, to) in &cfg.path_map {
        if let Some(rest) = abs_path.strip_prefix(from.as_str()) {
            if rest.is_empty() || rest.starts_with('/') || from.ends_with('/') {
                return format!("{to}{rest}");
            }
        }
    }
    abs_path.to_string()
}

fn s(v: &Value) -> Option<String> {
    v.as_str().map(str::to_string).filter(|x| !x.is_empty())
}

/// Pure half of the lookup, split out so it can be tested against canned API responses.
pub fn locate_in_item(
    item: &Value,
    episode_id: Option<&str>,
    position_s: f64,
) -> Result<(String, f64, f64, Media)> {
    let media = &item["media"];
    let meta = &media["metadata"];
    let mut info = Media {
        title: s(&meta["title"]),
        author: s(&meta["authorName"]).or_else(|| s(&meta["author"])),
        episode_title: None,
    };

    if item["mediaType"].as_str() == Some("podcast") || episode_id.is_some() {
        let id = episode_id.ok_or_else(|| anyhow!("podcast items need abs_episode_id"))?;
        let ep = media["episodes"]
            .as_array()
            .and_then(|eps| eps.iter().find(|e| e["id"].as_str() == Some(id)))
            .ok_or_else(|| anyhow!("episode {id} not found on item"))?;
        info.episode_title = s(&ep["title"]);
        let path = s(&ep["audioFile"]["metadata"]["path"])
            .or_else(|| s(&ep["audioTrack"]["metadata"]["path"]))
            .ok_or_else(|| anyhow!("episode {id} has no audio file on the server"))?;
        return Ok((path, 0.0, position_s.max(0.0), info));
    }

    // Books: `tracks` carries start offsets; fall back to summing `audioFiles` durations.
    let mut tracks: Vec<(f64, f64, String)> = Vec::new();
    if let Some(arr) = media["tracks"].as_array() {
        for t in arr {
            if let Some(p) = s(&t["metadata"]["path"]) {
                tracks.push((
                    t["startOffset"].as_f64().unwrap_or(0.0),
                    t["duration"].as_f64().unwrap_or(0.0),
                    p,
                ));
            }
        }
    }
    if tracks.is_empty() {
        if let Some(arr) = media["audioFiles"].as_array() {
            let mut files: Vec<&Value> = arr
                .iter()
                .filter(|f| !f["exclude"].as_bool().unwrap_or(false))
                .collect();
            files.sort_by_key(|f| f["index"].as_i64().unwrap_or(0));
            let mut at = 0.0;
            for f in files {
                let d = f["duration"].as_f64().unwrap_or(0.0);
                if let Some(p) = s(&f["metadata"]["path"]) {
                    tracks.push((at, d, p));
                }
                at += d;
            }
        }
    }
    if tracks.is_empty() {
        bail!("item has no audio tracks");
    }
    tracks.sort_by(|a, b| a.0.total_cmp(&b.0));
    let pos = position_s.max(0.0);
    let (start, _, path) = tracks
        .iter()
        .rev()
        .find(|(start, _, _)| *start <= pos)
        .unwrap_or(&tracks[0])
        .clone();
    Ok((path, start, pos - start, info))
}

pub async fn locate(
    cfg: &Config,
    http: &reqwest::Client,
    item_id: &str,
    episode_id: Option<&str>,
    position_s: f64,
) -> Result<Located> {
    let base = cfg
        .abs_url
        .as_deref()
        .ok_or_else(|| anyhow!("DIPLE_ABS_URL is not set"))?;
    let mut req = http
        .get(format!("{base}/api/items/{item_id}"))
        .query(&[("expanded", "1")]);
    if let Some(t) = &cfg.abs_token {
        req = req.bearer_auth(t);
    }
    let resp = req.send().await.context("reach Audiobookshelf")?;
    if !resp.status().is_success() {
        bail!(
            "Audiobookshelf returned {} for item {item_id}",
            resp.status()
        );
    }
    let item: Value = resp.json().await.context("parse Audiobookshelf item")?;
    let (path, track_start_s, offset_s, media) = locate_in_item(&item, episode_id, position_s)?;
    Ok(Located {
        path: map_path(cfg, &path),
        track_start_s,
        offset_s,
        media,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn multi_file_book_picks_the_right_track() {
        let item = json!({
            "mediaType": "book",
            "media": {
                "metadata": {"title": "Book", "authorName": "A. Writer"},
                "tracks": [
                    {"startOffset": 0.0, "duration": 100.0, "metadata": {"path": "/audiobooks/b/1.mp3"}},
                    {"startOffset": 100.0, "duration": 80.0, "metadata": {"path": "/audiobooks/b/2.mp3"}}
                ]
            }
        });
        let (p, start, off, m) = locate_in_item(&item, None, 130.5).unwrap();
        assert_eq!(p, "/audiobooks/b/2.mp3");
        assert_eq!(start, 100.0);
        assert!((off - 30.5).abs() < 1e-9);
        assert_eq!(m.author.as_deref(), Some("A. Writer"));
        let (p, _, off, _) = locate_in_item(&item, None, 99.9).unwrap();
        assert_eq!(p, "/audiobooks/b/1.mp3");
        assert!((off - 99.9).abs() < 1e-9);
    }

    #[test]
    fn audio_files_fallback_sums_durations() {
        let item = json!({
            "mediaType": "book",
            "media": {"metadata": {}, "audioFiles": [
                {"index": 2, "duration": 50.0, "metadata": {"path": "/a/2.m4b"}},
                {"index": 1, "duration": 60.0, "metadata": {"path": "/a/1.m4b"}}
            ]}
        });
        let (p, start, off, _) = locate_in_item(&item, None, 75.0).unwrap();
        assert_eq!((p.as_str(), start, off), ("/a/2.m4b", 60.0, 15.0));
    }

    #[test]
    fn podcast_episode_lookup() {
        let item = json!({
            "mediaType": "podcast",
            "media": {"metadata": {"title": "Show", "author": "Host"}, "episodes": [
                {"id": "ep1", "title": "One", "audioFile": {"metadata": {"path": "/podcasts/Show/one.mp3"}}}
            ]}
        });
        let (p, start, off, m) = locate_in_item(&item, Some("ep1"), 42.0).unwrap();
        assert_eq!(
            (p.as_str(), start, off),
            ("/podcasts/Show/one.mp3", 0.0, 42.0)
        );
        assert_eq!(m.episode_title.as_deref(), Some("One"));
        assert!(locate_in_item(&item, Some("nope"), 1.0).is_err());
        assert!(locate_in_item(&item, None, 1.0).is_err());
    }
}
