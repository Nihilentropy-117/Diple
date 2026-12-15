//! The snip pipeline: locate the file, transcribe a window around the press, snap to sentence
//! boundaries, cut the clip, write the sidecar.

use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::UNIX_EPOCH,
};

use anyhow::{Context, Result, anyhow, bail};
use time::OffsetDateTime;
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::{
    abs, audio,
    config::Config,
    db::Db,
    model::{Clip, FileRef, Media, SOURCE_PHONE, Snip, Status, Window, Word},
    sidecar, snap, stt, subs,
};

/// Breathing room so clips do not start or stop on a hard word edge.
const PAD_BEFORE_S: f64 = 0.20;
const PAD_AFTER_S: f64 = 0.35;

pub struct App {
    pub cfg: Config,
    pub db: Db,
    pub http: reqwest::Client,
    pub queue: mpsc::UnboundedSender<Uuid>,
    /// Serializes sidecar reads and writes.
    pub files: tokio::sync::Mutex<()>,
}

impl App {
    pub fn enqueue(&self, id: Uuid) {
        let _ = self.queue.send(id);
    }

    /// Save to the index and, once the snip is matched to a file, to its sidecar.
    pub async fn persist(&self, snip: &mut Snip) -> Result<()> {
        snip.updated_at = OffsetDateTime::now_utc();
        let _guard = self.files.lock().await;
        self.db.upsert(snip)?;
        if snip.file.is_some() {
            sidecar::upsert(&self.cfg, snip)?;
        }
        Ok(())
    }
}

/// Find `raw` inside a library root. Returns (root, path relative to root).
pub fn resolve_local(cfg: &Config, raw: &str) -> Result<(PathBuf, String)> {
    let given = Path::new(raw);
    let candidates: Vec<PathBuf> = if given.is_absolute() {
        vec![given.to_path_buf()]
    } else {
        cfg.library_roots.iter().map(|r| r.join(given)).collect()
    };
    for c in candidates {
        let Ok(canon) = c.canonicalize() else {
            continue;
        };
        if !canon.is_file() {
            continue;
        }
        for root in &cfg.library_roots {
            if let Ok(rel) = canon.strip_prefix(root) {
                return Ok((root.clone(), rel.to_string_lossy().into_owned()));
            }
        }
    }
    bail!("{raw} does not exist inside any library root")
}

async fn locate(app: &App, snip: &Snip) -> Result<(PathBuf, String, f64, f64, Option<Media>)> {
    if let Some(item) = &snip.source.abs_item_id {
        let found = abs::locate(
            &app.cfg,
            &app.http,
            item,
            snip.source.abs_episode_id.as_deref(),
            snip.position_s,
        )
        .await?;
        let (root, rel) = resolve_local(&app.cfg, &found.path).with_context(|| {
            format!(
                "Audiobookshelf reports the audio at {}, which this container cannot see; \
                 mount the library at the same path or set DIPLE_PATH_MAP",
                found.path
            )
        })?;
        Ok((
            root,
            rel,
            found.track_start_s,
            found.offset_s,
            Some(found.media),
        ))
    } else if let Some(path) = &snip.source.path {
        let (root, rel) = resolve_local(&app.cfg, path)?;
        Ok((root, rel, 0.0, snip.position_s.max(0.0), None))
    } else {
        bail!("snip has neither abs_item_id nor path")
    }
}

async fn file_hash(app: &Arc<App>, path: &Path, size: u64, mtime: i64) -> Result<String> {
    let key = path.to_string_lossy().into_owned();
    if let Some(h) = app.db.hash_get(&key, size, mtime)? {
        return Ok(h);
    }
    let p = path.to_path_buf();
    let hash = tokio::task::spawn_blocking(move || audio::sha256_file(&p)).await??;
    app.db.hash_put(&key, size, mtime, &hash)?;
    Ok(hash)
}

/// Cut (or re-cut) the clip for `[start, end]` and record it on the snip.
pub async fn cut(app: &App, snip: &mut Snip, start: f64, end: f64) -> Result<()> {
    let file = snip
        .file
        .clone()
        .ok_or_else(|| anyhow!("snip has no file"))?;
    let src = file.abs_path();
    let dir = sidecar::dir_for(&app.cfg, &file);
    tokio::fs::create_dir_all(&dir)
        .await
        .with_context(|| format!("create {}", dir.display()))?;
    let out = sidecar::clip_path(&app.cfg, &file, snip.id);
    let exact = audio::exact_seek(&src, app.cfg.seek_mode);
    audio::cut_clip(&src, start, end - start, &out, exact, &app.cfg.clip_bitrate).await?;
    let duration_s = audio::probe_duration(&out).await.unwrap_or(end - start);
    snip.clip = Some(Clip {
        file: sidecar::clip_name(snip.id),
        duration_s,
    });
    snip.start_s = Some(start);
    snip.end_s = Some(end);
    Ok(())
}

async fn run(app: &Arc<App>, snip: &mut Snip) -> Result<()> {
    let cfg = &app.cfg;

    // 1. Which file, and where in it.
    let (root, rel, track_start_s, offset_raw, media) = locate(app, snip).await?;
    let path = root.join(&rel);
    let meta = tokio::fs::metadata(&path)
        .await
        .with_context(|| format!("stat {}", path.display()))?;
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64);
    let duration_s = audio::probe_duration(&path).await?;
    if offset_raw > duration_s + 2.0 {
        bail!("position {offset_raw:.1}s is past the end of the file ({duration_s:.1}s)");
    }
    let offset_s = offset_raw.min(duration_s);
    let sha256 = file_hash(app, &path, meta.len(), mtime.unwrap_or(0)).await?;
    snip.file = Some(FileRef {
        root: root.to_string_lossy().into_owned(),
        rel_path: rel,
        sha256,
        size: meta.len(),
        duration_s,
        track_start_s,
        offset_s,
    });
    if let Some(m) = media {
        if m != Media::default() {
            snip.media = Some(m);
        }
    }
    app.persist(snip).await?; // the snip now lives in its sidecar even if later steps fail

    // 2. Window to transcribe: the capture span plus context on both sides.
    //    A requested wider window replaces the default one; it is transcribed whole, never stitched.
    //    Words the phone sent with the snip stand in for all of that, until a wider window is asked for.
    let capture = snip.capture_s;
    let supplied = match (&snip.pending_window, &snip.window) {
        (None, Some(w)) if w.source.as_deref() == Some(SOURCE_PHONE) && w.start_s < duration_s => {
            Some(w.clone())
        }
        _ => None,
    };
    let (win_start, win_end) = match (&supplied, snip.pending_window) {
        (Some(w), _) => (w.start_s, w.end_s.min(duration_s)),
        (None, Some(w)) => (w.start_s.max(0.0), w.end_s.min(duration_s)),
        (None, None) => (
            (offset_s - capture - cfg.lookback_extra_s).max(0.0),
            (offset_s + cfg.lookahead_s).min(duration_s),
        ),
    };
    let regenerating = snip.pending_window.is_some() && snip.clip.is_some();
    if win_end - win_start < 0.2 {
        bail!("nothing to capture at {offset_s:.1}s");
    }

    // 3-4. The words of the window: from the file's own subtitle track when it has one that
    //      covers this stretch, otherwise extract the audio and transcribe it.
    let embedded = if supplied.is_some() {
        None
    } else if cfg.use_subtitles {
        let sha256 = snip.file.as_ref().map(|f| f.sha256.clone()).unwrap_or_default();
        match subs::words(cfg, &path, &sha256, win_start, win_end).await {
            Ok(found) => found.filter(|(words, _)| !words.is_empty()),
            Err(e) => {
                tracing::warn!(id = %snip.id, "embedded subtitles unusable, transcribing instead: {e:#}");
                None
            }
        }
    } else {
        None
    };
    let (mut words, language, source) = match (supplied, embedded) {
        (Some(w), _) => {
            let words = w.words.into_iter().filter(|x| x.s < duration_s + 1.0).collect();
            (words, w.language, w.source)
        }
        (None, Some((words, language))) => (words, language, Some("subtitles".to_string())),
        (None, None) => {
            let exact = audio::exact_seek(&path, cfg.seek_mode);
            tokio::fs::create_dir_all(cfg.tmp_dir()).await?;
            let wav = cfg.tmp_dir().join(format!("{}.wav", snip.id));
            audio::extract_wav(&path, win_start, win_end - win_start, &wav, exact).await?;
            let result = stt::transcribe(cfg, &app.http, &cfg.stt_snip, &wav).await;
            let _ = tokio::fs::remove_file(&wav).await;
            let result = result?;
            let words: Vec<Word> = result
                .words
                .into_iter()
                .filter_map(|w| {
                    let text = w.word.trim().to_string();
                    (!text.is_empty() && w.end >= w.start).then(|| Word {
                        w: text,
                        s: round3(win_start + w.start),
                        e: round3(win_start + w.end),
                    })
                })
                .collect();
            (words, result.language, None)
        }
    };
    words.sort_by(|a, b| a.s.total_cmp(&b.s));
    snap::drop_stutters(&mut words);
    snip.window = Some(Window {
        start_s: win_start,
        end_s: win_end,
        language,
        source,
        words,
    });
    snip.pending_window = None;
    let words = &snip.window.as_ref().expect("just set").words;

    // A widened window keeps the boundaries the listener already has; only the text is rebuilt.
    if regenerating {
        if let (Some(start), Some(end)) = (snip.start_s, snip.end_s) {
            snip.text = Some(snap::text_between(words, start, end));
            snip.text_edited = false;
            return Ok(());
        }
    }

    // 5. Sentence-aligned boundaries, or raw times when no speech was found.
    let (start, end, text) = match snap::select(words, offset_s, capture) {
        Some(sel) => (
            (sel.start_s - PAD_BEFORE_S).max(0.0),
            (sel.end_s + PAD_AFTER_S).min(duration_s),
            sel.text,
        ),
        None => (
            (offset_s - capture).max(0.0),
            offset_s.max(0.2).min(duration_s),
            String::new(),
        ),
    };

    // 6. Clip.
    cut(app, snip, round3(start), round3(end)).await?;
    snip.text = Some(text);
    Ok(())
}

fn round3(v: f64) -> f64 {
    (v * 1000.0).round() / 1000.0
}

pub async fn process(app: &Arc<App>, id: Uuid) {
    let mut snip = match app.db.get(id) {
        Ok(Some(s)) => s,
        Ok(None) => return,
        Err(e) => {
            tracing::error!("load snip {id}: {e:#}");
            return;
        }
    };
    if snip.status == Status::Ready {
        return;
    }
    snip.status = Status::Processing;
    snip.attempts += 1;
    snip.error = None;
    if let Err(e) = app.persist(&mut snip).await {
        tracing::error!("save snip {id}: {e:#}");
    }

    match run(app, &mut snip).await {
        Ok(()) => {
            snip.status = Status::Ready;
            tracing::info!(%id, start = ?snip.start_s, end = ?snip.end_s, "snip ready");
        }
        Err(e) => {
            snip.status = Status::Failed;
            snip.error = Some(format!("{e:#}"));
            if e.downcast_ref::<stt::Permanent>().is_some() {
                // Trying again cannot help and may cost money: leave it for a manual retry.
                snip.attempts = snip.attempts.max(app.cfg.max_attempts);
                tracing::warn!(%id, "snip failed, will not be retried: {e:#}");
            } else {
                tracing::warn!(%id, attempt = snip.attempts, "snip failed: {e:#}");
            }
        }
    }

    // Deleted while we were working: clean up instead of resurrecting it.
    if matches!(app.db.get(id), Ok(None)) {
        let _guard = app.files.lock().await;
        let _ = sidecar::remove(&app.cfg, &snip);
        return;
    }
    if let Err(e) = app.persist(&mut snip).await {
        tracing::error!("save snip {id}: {e:#}");
    }
}

pub async fn worker(app: Arc<App>, mut rx: mpsc::UnboundedReceiver<Uuid>) {
    while let Some(id) = rx.recv().await {
        process(&app, id).await;
    }
}

/// Periodically re-queue failed snips, so an STT worker that was down gets another chance.
pub async fn sweeper(app: Arc<App>) {
    let mut tick = tokio::time::interval(std::time::Duration::from_secs(
        app.cfg.retry_interval_s.max(10),
    ));
    tick.tick().await; // first tick fires immediately
    loop {
        tick.tick().await;
        match app.db.retryable(app.cfg.max_attempts) {
            Ok(ids) => ids.into_iter().for_each(|id| app.enqueue(id)),
            Err(e) => tracing::error!("retry sweep: {e:#}"),
        }
    }
}
