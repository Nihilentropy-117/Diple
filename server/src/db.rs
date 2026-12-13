//! SQLite index. Sidecar files are the source of truth for resolved snips; this is a rebuildable cache
//! plus the home of snips that have not been matched to a file yet.

use std::{path::Path, sync::Mutex};

use anyhow::{Context, Result};
use rusqlite::{Connection, OptionalExtension, params};
use time::{UtcOffset, format_description::well_known::Rfc3339};
use uuid::Uuid;

use crate::model::{Snip, Status};

pub struct Db(Mutex<Connection>);

#[derive(Default, Debug)]
pub struct ListFilter {
    pub abs_item_id: Option<String>,
    pub abs_episode_id: Option<String>,
    pub status: Option<Status>,
    pub reviewed: Option<bool>,
    pub limit: u32,
    pub offset: u32,
}

impl Db {
    pub fn open(path: &Path) -> Result<Self> {
        let conn = Connection::open(path).with_context(|| format!("open {}", path.display()))?;
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE IF NOT EXISTS snips (
                 id TEXT PRIMARY KEY,
                 status TEXT NOT NULL,
                 created_at TEXT NOT NULL,
                 abs_item_id TEXT,
                 abs_episode_id TEXT,
                 file_rel TEXT,
                 attempts INTEGER NOT NULL DEFAULT 0,
                 json TEXT NOT NULL
             );
             CREATE INDEX IF NOT EXISTS snips_created ON snips(created_at);
             CREATE INDEX IF NOT EXISTS snips_item ON snips(abs_item_id, abs_episode_id);
             CREATE TABLE IF NOT EXISTS file_hashes (
                 path TEXT PRIMARY KEY,
                 size INTEGER NOT NULL,
                 mtime INTEGER NOT NULL,
                 sha256 TEXT NOT NULL
             );",
        )?;
        // Added after the first release; older databases gain the column here.
        let _ = conn.execute(
            "ALTER TABLE snips ADD COLUMN reviewed INTEGER NOT NULL DEFAULT 0",
            [],
        );
        Ok(Db(Mutex::new(conn)))
    }

    fn conn(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn upsert(&self, snip: &Snip) -> Result<()> {
        let created = snip.created_at.to_offset(UtcOffset::UTC).format(&Rfc3339)?;
        let json = serde_json::to_string(snip)?;
        self.conn().execute(
            "INSERT INTO snips (id, status, created_at, abs_item_id, abs_episode_id, file_rel, attempts, json, reviewed)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(id) DO UPDATE SET status=?2, created_at=?3, abs_item_id=?4, abs_episode_id=?5,
                 file_rel=?6, attempts=?7, json=?8, reviewed=?9",
            params![
                snip.id.to_string(),
                snip.status.as_str(),
                created,
                snip.source.abs_item_id,
                snip.source.abs_episode_id,
                snip.file.as_ref().map(|f| f.rel_path.clone()),
                snip.attempts,
                json,
                snip.reviewed_at.is_some()
            ],
        )?;
        Ok(())
    }

    pub fn get(&self, id: Uuid) -> Result<Option<Snip>> {
        let json: Option<String> = self
            .conn()
            .query_row(
                "SELECT json FROM snips WHERE id = ?1",
                [id.to_string()],
                |r| r.get(0),
            )
            .optional()?;
        json.map(|j| serde_json::from_str(&j).context("corrupt snip row"))
            .transpose()
    }

    pub fn is_empty(&self) -> Result<bool> {
        let n: i64 = self
            .conn()
            .query_row("SELECT COUNT(*) FROM snips", [], |r| r.get(0))?;
        Ok(n == 0)
    }

    pub fn delete(&self, id: Uuid) -> Result<bool> {
        Ok(self
            .conn()
            .execute("DELETE FROM snips WHERE id = ?1", [id.to_string()])?
            > 0)
    }

    pub fn list(&self, f: &ListFilter) -> Result<Vec<Snip>> {
        let mut sql = String::from("SELECT json FROM snips WHERE 1=1");
        let mut args: Vec<String> = Vec::new();
        if let Some(v) = &f.abs_item_id {
            args.push(v.clone());
            sql.push_str(&format!(" AND abs_item_id = ?{}", args.len()));
        }
        if let Some(v) = &f.abs_episode_id {
            args.push(v.clone());
            sql.push_str(&format!(" AND abs_episode_id = ?{}", args.len()));
        }
        if let Some(v) = f.status {
            args.push(v.as_str().to_string());
            sql.push_str(&format!(" AND status = ?{}", args.len()));
        }
        if let Some(r) = f.reviewed {
            sql.push_str(if r {
                " AND reviewed = 1"
            } else {
                " AND reviewed = 0"
            });
        }
        let limit = if f.limit == 0 { 100 } else { f.limit.min(1000) };
        sql.push_str(&format!(
            " ORDER BY created_at DESC, id LIMIT {} OFFSET {}",
            limit, f.offset
        ));
        let conn = self.conn();
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |r| {
            r.get::<_, String>(0)
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(serde_json::from_str(&row?).context("corrupt snip row")?);
        }
        Ok(out)
    }

    /// Snips the worker should pick up at startup: anything left pending or mid-flight.
    pub fn unfinished(&self) -> Result<Vec<Uuid>> {
        self.ids(
            "SELECT id FROM snips WHERE status IN ('pending','processing') ORDER BY created_at",
            0,
        )
    }

    pub fn retryable(&self, max_attempts: u32) -> Result<Vec<Uuid>> {
        self.ids(
            "SELECT id FROM snips WHERE status = 'failed' AND attempts < ?1 ORDER BY created_at",
            max_attempts,
        )
    }

    fn ids(&self, sql: &str, arg: u32) -> Result<Vec<Uuid>> {
        let conn = self.conn();
        let mut stmt = conn.prepare(sql)?;
        let map = |r: &rusqlite::Row<'_>| r.get::<_, String>(0);
        let rows: Vec<String> = if stmt.parameter_count() == 0 {
            stmt.query_map([], map)?.collect::<rusqlite::Result<_>>()?
        } else {
            stmt.query_map([arg], map)?
                .collect::<rusqlite::Result<_>>()?
        };
        Ok(rows
            .iter()
            .filter_map(|s| Uuid::parse_str(s).ok())
            .collect())
    }

    pub fn hash_get(&self, path: &str, size: u64, mtime: i64) -> Result<Option<String>> {
        Ok(self
            .conn()
            .query_row(
                "SELECT sha256 FROM file_hashes WHERE path = ?1 AND size = ?2 AND mtime = ?3",
                params![path, size as i64, mtime],
                |r| r.get(0),
            )
            .optional()?)
    }

    pub fn hash_put(&self, path: &str, size: u64, mtime: i64, sha256: &str) -> Result<()> {
        self.conn().execute(
            "INSERT INTO file_hashes (path, size, mtime, sha256) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(path) DO UPDATE SET size=?2, mtime=?3, sha256=?4",
            params![path, size as i64, mtime, sha256],
        )?;
        Ok(())
    }
}
