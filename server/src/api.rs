use std::sync::Arc;

use axum::{
    Json, Router,
    extract::{Path, Query, Request, State},
    http::{StatusCode, header::AUTHORIZATION},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use serde::Deserialize;
use serde_json::json;
use time::OffsetDateTime;
use tower::ServiceExt;
use tower_http::services::ServeFile;
use uuid::Uuid;

use crate::{
    audio,
    db::ListFilter,
    model::{CreateSnip, ExtendSnip, Snip, Span, Status, UpdateSnip},
    pipeline::{self, App},
    sidecar, snap,
};

pub enum ApiError {
    NotFound,
    Unauthorized,
    BadRequest(String),
    Conflict(String),
    Internal(anyhow::Error),
}

impl From<anyhow::Error> for ApiError {
    fn from(e: anyhow::Error) -> Self {
        ApiError::Internal(e)
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let (code, msg) = match self {
            ApiError::NotFound => (StatusCode::NOT_FOUND, "not found".to_string()),
            ApiError::Unauthorized => (
                StatusCode::UNAUTHORIZED,
                "missing or wrong token".to_string(),
            ),
            ApiError::BadRequest(m) => (StatusCode::BAD_REQUEST, m),
            ApiError::Conflict(m) => (StatusCode::CONFLICT, m),
            ApiError::Internal(e) => {
                tracing::error!("request failed: {e:#}");
                (StatusCode::INTERNAL_SERVER_ERROR, format!("{e:#}"))
            }
        };
        (code, Json(json!({ "error": msg }))).into_response()
    }
}

type ApiResult<T> = Result<T, ApiError>;

fn same(a: &str, b: &str) -> bool {
    a.len() == b.len()
        && a.bytes()
            .zip(b.bytes())
            .fold(0u8, |acc, (x, y)| acc | (x ^ y))
            == 0
}

async fn auth(State(app): State<Arc<App>>, req: Request, next: Next) -> Response {
    let Some(expected) = app.cfg.token.as_deref() else {
        return next.run(req).await;
    };
    let from_header = req
        .headers()
        .get(AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(|t| same(t.trim(), expected))
        .unwrap_or(false);
    // `?token=` lets audio players fetch clips without custom headers.
    let from_query = req
        .uri()
        .query()
        .map(|q| {
            q.split('&')
                .filter_map(|kv| kv.strip_prefix("token="))
                .any(|t| same(t, expected))
        })
        .unwrap_or(false);
    if from_header || from_query {
        next.run(req).await
    } else {
        ApiError::Unauthorized.into_response()
    }
}

pub fn router(app: Arc<App>) -> Router {
    let v1 = Router::new()
        .route("/snips", post(create).get(list))
        .route("/snips/{id}", get(fetch).patch(update).delete(remove))
        .route("/snips/{id}/clip", get(clip))
        .route("/snips/{id}/window", get(window_audio))
        .route("/snips/{id}/extend", post(extend))
        .route("/snips/{id}/retry", post(retry))
        .route("/admin/reindex", post(reindex))
        .layer(middleware::from_fn_with_state(app.clone(), auth));
    Router::new()
        .route("/healthz", get(|| async { Json(json!({ "ok": true })) }))
        .nest("/v1", v1)
        .with_state(app)
}

async fn create(
    State(app): State<Arc<App>>,
    Json(body): Json<CreateSnip>,
) -> ApiResult<(StatusCode, Json<Snip>)> {
    if !body.position_s.is_finite() || body.position_s < 0.0 {
        return Err(ApiError::BadRequest(
            "position_s must be a non-negative number".into(),
        ));
    }
    let has_item = body
        .source
        .abs_item_id
        .as_deref()
        .is_some_and(|s| !s.is_empty());
    let has_path = body.source.path.as_deref().is_some_and(|s| !s.is_empty());
    if has_item == has_path {
        return Err(ApiError::BadRequest(
            "source needs exactly one of abs_item_id or path".into(),
        ));
    }
    let capture_s = body.capture_s.unwrap_or(app.cfg.capture_s);
    if !(5.0..=600.0).contains(&capture_s) {
        return Err(ApiError::BadRequest(
            "capture_s must be between 5 and 600".into(),
        ));
    }
    if let Some(id) = body.id {
        if let Some(existing) = app.db.get(id)? {
            return Ok((StatusCode::OK, Json(existing.summary())));
        }
    }
    let window = body
        .window
        .map(|w| w.into_window())
        .transpose()
        .map_err(ApiError::BadRequest)?;
    let now = OffsetDateTime::now_utc();
    let snip = Snip {
        id: body.id.unwrap_or_else(Uuid::new_v4),
        status: Status::Pending,
        error: None,
        attempts: 0,
        created_at: body.pressed_at.unwrap_or(now),
        updated_at: now,
        source: body.source,
        position_s: body.position_s,
        capture_s,
        note: body.note.filter(|n| !n.trim().is_empty()),
        media: None,
        file: None,
        start_s: None,
        end_s: None,
        text: None,
        window,
        clip: None,
        reviewed_at: None,
        text_edited: false,
        pending_window: None,
    };
    app.db.upsert(&snip)?;
    app.enqueue(snip.id);
    Ok((StatusCode::ACCEPTED, Json(snip.summary())))
}

#[derive(Deserialize, Default)]
struct ListParams {
    item: Option<String>,
    episode: Option<String>,
    status: Option<Status>,
    reviewed: Option<bool>,
    q: Option<String>,
    limit: Option<u32>,
    offset: Option<u32>,
}

async fn list(
    State(app): State<Arc<App>>,
    Query(p): Query<ListParams>,
) -> ApiResult<Json<serde_json::Value>> {
    let snips = app.db.list(&ListFilter {
        abs_item_id: p.item,
        abs_episode_id: p.episode,
        status: p.status,
        reviewed: p.reviewed,
        q: p.q,
        limit: p.limit.unwrap_or(100),
        offset: p.offset.unwrap_or(0),
    })?;
    let out: Vec<Snip> = snips.iter().map(Snip::summary).collect();
    Ok(Json(json!({ "snips": out })))
}

fn load(app: &App, id: Uuid) -> ApiResult<Snip> {
    app.db.get(id)?.ok_or(ApiError::NotFound)
}

async fn fetch(State(app): State<Arc<App>>, Path(id): Path<Uuid>) -> ApiResult<Json<Snip>> {
    Ok(Json(load(&app, id)?))
}

async fn update(
    State(app): State<Arc<App>>,
    Path(id): Path<Uuid>,
    Json(body): Json<UpdateSnip>,
) -> ApiResult<Json<Snip>> {
    let mut snip = load(&app, id)?;
    if let Some(note) = body.note {
        snip.note = note.filter(|n| !n.trim().is_empty());
    }
    if body.start_s.is_some() || body.end_s.is_some() {
        if snip.status != Status::Ready {
            return Err(ApiError::Conflict(
                "boundaries can only be edited once the snip is ready".into(),
            ));
        }
        let duration = snip.file.as_ref().map(|f| f.duration_s).unwrap_or(f64::MAX);
        let start = body.start_s.or(snip.start_s).unwrap_or(0.0);
        let end = body.end_s.or(snip.end_s).unwrap_or(0.0);
        if !start.is_finite()
            || !end.is_finite()
            || start < 0.0
            || end > duration + 0.5
            || end - start < 0.5
        {
            return Err(ApiError::BadRequest(
                "need 0 <= start_s < end_s <= file duration, at least 0.5 s apart".into(),
            ));
        }
        if end - start > 900.0 {
            return Err(ApiError::BadRequest(
                "a snip may be at most 15 minutes long".into(),
            ));
        }
        pipeline::cut(&app, &mut snip, start, end.min(duration)).await?;
        if let Some(w) = &snip.window {
            // Outside the transcribed window there are no words; the text covers what is known.
            snip.text = Some(snap::text_between(&w.words, start, end));
        }
    }
    if let Some(text) = body.text {
        // A text edit corrects the transcript itself, for the stretch the snip covers. The clip
        // audio is untouched. Later boundary moves then pick the corrected words up.
        let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
        if let (Some(w), Some(s), Some(e)) = (snip.window.as_mut(), snip.start_s, snip.end_s) {
            if snap::text_between(&w.words, s, e) != text {
                snap::rewrite(&mut w.words, s, e, &text);
                snip.text_edited = true;
            }
        } else if snip.text.as_deref() != Some(text.as_str()) {
            snip.text_edited = true;
        }
        snip.text = Some(text);
    }
    match body.reviewed {
        Some(true) if snip.reviewed_at.is_none() => {
            snip.reviewed_at = Some(OffsetDateTime::now_utc())
        }
        Some(false) => snip.reviewed_at = None,
        _ => {}
    }
    app.persist(&mut snip).await?;
    Ok(Json(snip))
}

async fn remove(State(app): State<Arc<App>>, Path(id): Path<Uuid>) -> ApiResult<StatusCode> {
    let snip = load(&app, id)?;
    let _guard = app.files.lock().await;
    sidecar::remove(&app.cfg, &snip)?;
    app.db.delete(id)?;
    clear_window_cache(&app, id, None).await;
    Ok(StatusCode::NO_CONTENT)
}

async fn clip(
    State(app): State<Arc<App>>,
    Path(id): Path<Uuid>,
    req: Request,
) -> ApiResult<Response> {
    let snip = load(&app, id)?;
    let (Some(file), Some(_)) = (&snip.file, &snip.clip) else {
        return Err(ApiError::NotFound);
    };
    let path = sidecar::clip_path(&app.cfg, file, id);
    if !path.is_file() {
        return Err(ApiError::NotFound);
    }
    // ServeFile handles Range requests, which audio players rely on for seeking.
    match ServeFile::new(path).oneshot(req).await {
        Ok(resp) => Ok(resp.into_response()),
        Err(e) => Err(ApiError::Internal(anyhow::anyhow!("serve clip: {e}"))),
    }
}

/// Transcribe further out on either side, then rebuild the snip from the whole wider window.
async fn extend(
    State(app): State<Arc<App>>,
    Path(id): Path<Uuid>,
    Json(body): Json<ExtendSnip>,
) -> ApiResult<(StatusCode, Json<Snip>)> {
    let mut snip = load(&app, id)?;
    let (Some(file), Some(window)) = (snip.file.clone(), snip.window.as_ref()) else {
        return Err(ApiError::Conflict(
            "the snip has no transcript window yet".into(),
        ));
    };
    if matches!(snip.status, Status::Pending | Status::Processing) {
        return Err(ApiError::Conflict(
            "the snip is still being processed".into(),
        ));
    }
    let before = body.before_s.unwrap_or(0.0);
    let after = body.after_s.unwrap_or(0.0);
    if !(0.0..=300.0).contains(&before) || !(0.0..=300.0).contains(&after) || before + after <= 0.0
    {
        return Err(ApiError::BadRequest(
            "before_s and after_s must be 0 to 300, and not both zero".into(),
        ));
    }
    let start = (window.start_s - before).max(0.0);
    let end = (window.end_s + after).min(file.duration_s);
    if start >= window.start_s - 0.5 && end <= window.end_s + 0.5 {
        return Err(ApiError::Conflict(
            "the window already reaches the edge of the file in that direction".into(),
        ));
    }
    if end - start > 1200.0 {
        return Err(ApiError::BadRequest(
            "a transcript window may be at most 20 minutes long".into(),
        ));
    }
    snip.pending_window = Some(Span {
        start_s: start,
        end_s: end,
    });
    snip.status = Status::Pending;
    snip.error = None;
    snip.attempts = 0;
    app.persist(&mut snip).await?;
    app.enqueue(id);
    Ok((StatusCode::ACCEPTED, Json(snip.summary())))
}

async fn clear_window_cache(app: &App, id: Uuid, keep: Option<&std::path::Path>) {
    let Ok(mut dir) = tokio::fs::read_dir(app.cfg.cache_dir()).await else {
        return;
    };
    let prefix = format!("{id}-");
    while let Ok(Some(entry)) = dir.next_entry().await {
        let path = entry.path();
        let ours = entry.file_name().to_string_lossy().starts_with(&prefix);
        if ours && keep != Some(path.as_path()) {
            let _ = tokio::fs::remove_file(path).await;
        }
    }
}

/// Audio of the whole transcript window, so the review screen can seek beyond the clip.
/// Cut on first request and cached; the cache is disposable.
async fn window_audio(
    State(app): State<Arc<App>>,
    Path(id): Path<Uuid>,
    req: Request,
) -> ApiResult<Response> {
    let snip = load(&app, id)?;
    let (Some(file), Some(window)) = (&snip.file, &snip.window) else {
        return Err(ApiError::NotFound);
    };
    let dir = app.cfg.cache_dir();
    tokio::fs::create_dir_all(&dir)
        .await
        .map_err(|e| ApiError::Internal(e.into()))?;
    let name = format!(
        "{id}-{}-{}.m4a",
        (window.start_s * 1000.0) as u64,
        (window.end_s * 1000.0) as u64
    );
    let path = dir.join(name);
    if !path.is_file() {
        let src = file.abs_path();
        let exact = audio::exact_seek(&src, app.cfg.seek_mode);
        audio::cut_clip(
            &src,
            window.start_s,
            window.end_s - window.start_s,
            &path,
            exact,
            &app.cfg.clip_bitrate,
        )
        .await?;
        clear_window_cache(&app, id, Some(&path)).await;
    }
    match ServeFile::new(path).oneshot(req).await {
        Ok(resp) => Ok(resp.into_response()),
        Err(e) => Err(ApiError::Internal(anyhow::anyhow!(
            "serve window audio: {e}"
        ))),
    }
}

async fn retry(
    State(app): State<Arc<App>>,
    Path(id): Path<Uuid>,
) -> ApiResult<(StatusCode, Json<Snip>)> {
    let mut snip = load(&app, id)?;
    snip.status = Status::Pending;
    snip.error = None;
    snip.attempts = 0;
    app.persist(&mut snip).await?;
    app.enqueue(id);
    Ok((StatusCode::ACCEPTED, Json(snip.summary())))
}

/// Rebuild the index from sidecar files on disk.
async fn reindex(State(app): State<Arc<App>>) -> ApiResult<Json<serde_json::Value>> {
    let scan_app = app.clone();
    let snips = tokio::task::spawn_blocking(move || sidecar::scan(&scan_app.cfg))
        .await
        .map_err(|e| ApiError::Internal(e.into()))??;
    let mut requeued = 0;
    for snip in &snips {
        app.db.upsert(snip)?;
        if matches!(snip.status, Status::Pending | Status::Processing) {
            app.enqueue(snip.id);
            requeued += 1;
        }
    }
    Ok(Json(
        json!({ "indexed": snips.len(), "requeued": requeued }),
    ))
}
