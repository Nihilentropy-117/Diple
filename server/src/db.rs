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
    /// Case-insensitive substring of the quote, note, title, author or episode title.
    pub q: Option<String>,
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
        if let Some(q) = f.q.as_deref().map(str::trim).filter(|q| !q.is_empty()) {
            // The quote is searched, not the transcript window: words outside the snip must not match.
            args.push(format!("%{}%", like_escape(q)));
            let n = args.len();
            let fields = [
                "$.text",
                "$.note",
                "$.media.title",
                "$.media.author",
                "$.media.episode_title",
            ]
            .map(|path| format!("json_extract(json,'{path}') LIKE ?{n} ESCAPE '\\'"));
            sql.push_str(&format!(" AND ({})", fields.join(" OR ")));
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

/// Make `%`, `_` and `\` in a search term match themselves under `LIKE ... ESCAPE '\'`.
fn like_escape(q: &str) -> String {
    let mut out = String::with_capacity(q.len());
    for c in q.chars() {
        if matches!(c, '\\' | '%' | '_') {
            out.push('\\');
        }
        out.push(c);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Media, Source, Window, Word};
    use time::OffsetDateTime;

    fn snip(text: &str, note: Option<&str>, media: Media) -> Snip {
        let now = OffsetDateTime::now_utc();
        Snip {
            id: Uuid::new_v4(),
            status: Status::Ready,
            error: None,
            attempts: 0,
            created_at: now,
            updated_at: now,
            source: Source::default(),
            position_s: 10.0,
            capture_s: 45.0,
            note: note.map(str::to_string),
            media: Some(media),
            file: None,
            start_s: Some(1.0),
            end_s: Some(9.0),
            text: Some(text.to_string()),
            window: Some(Window {
                start_s: 0.0,
                end_s: 20.0,
                language: None,
                source: None,
                words: vec![Word {
                    w: "outsideword".into(),
                    s: 15.0,
                    e: 16.0,
                }],
            }),
            clip: None,
            reviewed_at: None,
            text_edited: false,
            pending_window: None,
        }
    }

    fn media(title: &str, author: &str, episode: Option<&str>) -> Media {
        Media {
            title: Some(title.into()),
            author: Some(author.into()),
            episode_title: episode.map(str::to_string),
        }
    }

    fn open() -> (tempfile::TempDir, Db) {
        let dir = tempfile::tempdir().unwrap();
        let db = Db::open(&dir.path().join("t.db")).unwrap();
        (dir, db)
    }

    fn search(db: &Db, q: &str) -> Vec<String> {
        let mut found: Vec<String> = db
            .list(&ListFilter {
                q: Some(q.into()),
                ..Default::default()
            })
            .unwrap()
            .into_iter()
            .map(|s| s.text.unwrap_or_default())
            .collect();
        found.sort();
        found
    }

    #[test]
    fn search_matches_each_field_and_ignores_case() {
        let (_dir, db) = open();
        db.upsert(&snip(
            "The obstacle is the way.",
            Some("for Sam"),
            media("Meditations", "Aurelius, Marcus", None),
        ))
        .unwrap();
        db.upsert(&snip(
            "Second quote.",
            None,
            media("Some Show", "Host", Some("Episode Nine")),
        ))
        .unwrap();

        assert_eq!(search(&db, "OBSTACLE"), ["The obstacle is the way."]);
        assert_eq!(search(&db, "sam"), ["The obstacle is the way."]);
        assert_eq!(search(&db, "meditat"), ["The obstacle is the way."]);
        assert_eq!(search(&db, "aurelius"), ["The obstacle is the way."]);
        assert_eq!(search(&db, "episode nine"), ["Second quote."]);
        assert_eq!(search(&db, "nothing like this"), Vec::<String>::new());
        // Blank means no filter.
        assert_eq!(search(&db, "  ").len(), 2);
    }

    #[test]
    fn search_skips_the_transcript_window() {
        let (_dir, db) = open();
        db.upsert(&snip("Inside.", None, media("T", "A", None)))
            .unwrap();
        assert!(search(&db, "outsideword").is_empty());
    }

    #[test]
    fn search_takes_wildcards_literally() {
        let (_dir, db) = open();
        db.upsert(&snip("100% sure", None, media("T", "A", None)))
            .unwrap();
        db.upsert(&snip("snake_case", None, media("T", "A", None)))
            .unwrap();
        db.upsert(&snip("plain words", None, media("T", "A", None)))
            .unwrap();
        assert_eq!(search(&db, "%"), ["100% sure"]);
        assert_eq!(search(&db, "_"), ["snake_case"]);
        assert_eq!(search(&db, "e_c"), ["snake_case"]);
    }

    #[test]
    fn search_combines_with_reviewed() {
        let (_dir, db) = open();
        let mut kept = snip("kept quote", None, media("T", "A", None));
        kept.reviewed_at = Some(OffsetDateTime::now_utc());
        db.upsert(&kept).unwrap();
        db.upsert(&snip("open quote", None, media("T", "A", None)))
            .unwrap();
        let found = db
            .list(&ListFilter {
                q: Some("quote".into()),
                reviewed: Some(true),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].text.as_deref(), Some("kept quote"));
    }
}
