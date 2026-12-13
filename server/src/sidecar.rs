//! Per-audio-file snip storage: `.snips/<audio filename>.json` plus one `.m4a` per snip.

use std::{
    fs,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, bail};
use uuid::Uuid;
use walkdir::WalkDir;

use crate::{
    config::{Config, SidecarMode},
    model::{FileRef, SIDECAR_SCHEMA, Sidecar, SidecarAudio, Snip},
};

pub const DIR_NAME: &str = ".snips";

fn central_root(cfg: &Config, root: &Path) -> PathBuf {
    let name: String = root.to_string_lossy().trim_matches('/').replace('/', "_");
    cfg.data_dir
        .join("sidecars")
        .join(if name.is_empty() { "root".into() } else { name })
}

/// Folder holding the sidecar and clips for one audio file.
pub fn dir_for(cfg: &Config, file: &FileRef) -> PathBuf {
    let rel_parent = Path::new(&file.rel_path)
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_default();
    match cfg.sidecar_mode {
        SidecarMode::Beside => Path::new(&file.root).join(rel_parent).join(DIR_NAME),
        SidecarMode::Central => central_root(cfg, Path::new(&file.root)).join(rel_parent),
    }
}

pub fn sidecar_path(cfg: &Config, file: &FileRef) -> PathBuf {
    dir_for(cfg, file).join(format!("{}.json", file.filename()))
}

pub fn clip_name(id: Uuid) -> String {
    format!("{id}.m4a")
}

pub fn clip_path(cfg: &Config, file: &FileRef, id: Uuid) -> PathBuf {
    dir_for(cfg, file).join(clip_name(id))
}

fn ensure_dir(cfg: &Config, dir: &Path) -> Result<()> {
    fs::create_dir_all(dir).with_context(|| format!("create {}", dir.display()))?;
    if cfg.sidecar_mode == SidecarMode::Beside {
        // Audiobookshelf already skips dot-folders; `.ignore` covers other scanners that honor it.
        let marker = dir.join(".ignore");
        if !marker.exists() {
            let _ = fs::write(&marker, b"");
        }
    }
    Ok(())
}

fn read(path: &Path) -> Result<Option<Sidecar>> {
    match fs::read(path) {
        Ok(bytes) => {
            let sc: Sidecar = serde_json::from_slice(&bytes)
                .with_context(|| format!("sidecar {} is not valid", path.display()))?;
            if sc.schema > SIDECAR_SCHEMA {
                bail!(
                    "sidecar {} uses schema {}, newer than this server understands",
                    path.display(),
                    sc.schema
                );
            }
            Ok(Some(sc))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e).with_context(|| format!("read {}", path.display())),
    }
}

fn write(path: &Path, sc: &Sidecar) -> Result<()> {
    let tmp = path.with_extension("json.part");
    fs::write(&tmp, serde_json::to_vec_pretty(sc)?)
        .with_context(|| format!("write {}", tmp.display()))?;
    fs::rename(&tmp, path).with_context(|| format!("replace {}", path.display()))?;
    Ok(())
}

/// Insert or replace one snip in its file's sidecar. The snip must already be matched to a file.
pub fn upsert(cfg: &Config, snip: &Snip) -> Result<()> {
    let file = snip.file.as_ref().context("snip has no file yet")?;
    let dir = dir_for(cfg, file);
    ensure_dir(cfg, &dir)?;
    let path = sidecar_path(cfg, file);
    let mut sc = read(&path)?.unwrap_or(Sidecar {
        schema: SIDECAR_SCHEMA,
        audio: SidecarAudio {
            filename: file.filename(),
            sha256: file.sha256.clone(),
            size: file.size,
            duration_s: file.duration_s,
        },
        media: None,
        snips: Vec::new(),
    });
    sc.schema = SIDECAR_SCHEMA;
    if snip.media.is_some() {
        sc.media = snip.media.clone();
    }
    match sc.snips.iter_mut().find(|s| s.id == snip.id) {
        Some(slot) => *slot = snip.clone(),
        None => sc.snips.push(snip.clone()),
    }
    sc.snips.sort_by(|a, b| {
        let key = |s: &Snip| s.file.as_ref().map(|f| f.offset_s).unwrap_or(0.0);
        key(a).total_cmp(&key(b))
    });
    write(&path, &sc)
}

/// Drop a snip and its clip. Removes the sidecar itself once it is empty.
pub fn remove(cfg: &Config, snip: &Snip) -> Result<()> {
    let Some(file) = snip.file.as_ref() else {
        return Ok(());
    };
    let _ = fs::remove_file(clip_path(cfg, file, snip.id));
    let path = sidecar_path(cfg, file);
    if let Some(mut sc) = read(&path)? {
        sc.snips.retain(|s| s.id != snip.id);
        if sc.snips.is_empty() {
            let _ = fs::remove_file(&path);
        } else {
            write(&path, &sc)?;
        }
    }
    Ok(())
}

/// Read every sidecar under the library roots. Each snip's `file.root`/`rel_path` is rewritten to
/// where the sidecar was actually found, so a moved or remounted library reindexes cleanly.
pub fn scan(cfg: &Config) -> Result<Vec<Snip>> {
    let mut out = Vec::new();
    for root in &cfg.library_roots {
        let (walk_root, beside) = match cfg.sidecar_mode {
            SidecarMode::Beside => (root.clone(), true),
            SidecarMode::Central => (central_root(cfg, root), false),
        };
        if !walk_root.exists() {
            continue;
        }
        for entry in WalkDir::new(&walk_root)
            .follow_links(false)
            .into_iter()
            .filter_map(|e| e.ok())
        {
            let p = entry.path();
            if !entry.file_type().is_file()
                || p.extension().and_then(|e| e.to_str()) != Some("json")
            {
                continue;
            }
            let Some(dir) = p.parent() else { continue };
            let audio_dir = if beside {
                if dir.file_name().and_then(|n| n.to_str()) != Some(DIR_NAME) {
                    continue;
                }
                let Some(parent) = dir.parent() else { continue };
                parent.to_path_buf()
            } else {
                dir.to_path_buf()
            };
            let Ok(rel_dir) = audio_dir.strip_prefix(&walk_root) else {
                continue;
            };
            let sc = match read(p) {
                Ok(Some(sc)) => sc,
                Ok(None) => continue,
                Err(e) => {
                    tracing::warn!("skipping sidecar: {e:#}");
                    continue;
                }
            };
            let rel_path = rel_dir
                .join(&sc.audio.filename)
                .to_string_lossy()
                .into_owned();
            for mut snip in sc.snips {
                if let Some(f) = snip.file.as_mut() {
                    f.root = root.to_string_lossy().into_owned();
                    f.rel_path = rel_path.clone();
                }
                if snip.media.is_none() {
                    snip.media = sc.media.clone();
                }
                out.push(snip);
            }
        }
    }
    Ok(out)
}
