mod abs;
mod api;
mod audio;
mod config;
mod db;
mod model;
mod pipeline;
mod sidecar;
mod snap;
mod stt;
mod subs;

use std::sync::Arc;

use anyhow::{Context, Result};
use tokio::sync::mpsc;

use crate::{config::Config, db::Db, pipeline::App};

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "diple_server=info".into()),
        )
        .init();

    let cfg = Config::from_env()?;
    std::fs::create_dir_all(&cfg.data_dir)
        .with_context(|| format!("create {}", cfg.data_dir.display()))?;
    // Leftover extraction files from a previous run are safe to drop.
    let _ = std::fs::remove_dir_all(cfg.tmp_dir());
    std::fs::create_dir_all(cfg.tmp_dir())?;

    if cfg.token.is_none() {
        tracing::warn!("DIPLE_TOKEN is not set: the API is open to anyone who can reach it");
    }
    if cfg.abs_url.is_none() {
        tracing::warn!("DIPLE_ABS_URL is not set: only snips with a direct path will resolve");
    }

    let db = Db::open(&cfg.db_path())?;
    let http = reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(10))
        .build()?;
    let (tx, rx) = mpsc::unbounded_channel();
    let listen = cfg.listen.clone();
    let app = Arc::new(App {
        cfg,
        db,
        http,
        queue: tx,
        files: tokio::sync::Mutex::new(()),
    });

    // A fresh or lost index is rebuilt from the sidecar files in the library.
    if app.db.is_empty()? {
        let scan_app = app.clone();
        let found = tokio::task::spawn_blocking(move || sidecar::scan(&scan_app.cfg)).await??;
        for snip in &found {
            app.db.upsert(snip)?;
        }
        if !found.is_empty() {
            tracing::info!("rebuilt index from sidecars: {} snips", found.len());
        }
    }

    for id in app.db.unfinished()? {
        app.enqueue(id);
    }
    tokio::spawn(pipeline::worker(app.clone(), rx));
    tokio::spawn(pipeline::sweeper(app.clone()));

    let listener = tokio::net::TcpListener::bind(&listen)
        .await
        .with_context(|| format!("bind {listen}"))?;
    tracing::info!(
        "listening on {listen}; libraries: {:?}",
        app.cfg.library_roots
    );
    tracing::info!(
        "speech-to-text: snips {}, whole files {}",
        describe_stt(&app.cfg, &app.cfg.stt_snip),
        describe_stt(&app.cfg, &app.cfg.stt_file)
    );
    axum::serve(listener, api::router(app))
        .with_graceful_shutdown(shutdown())
        .await?;
    Ok(())
}

async fn shutdown() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let term = async {
        if let Ok(mut s) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            s.recv().await;
        }
    };
    #[cfg(not(unix))]
    let term = std::future::pending::<()>();
    tokio::select! { _ = ctrl_c => {}, _ = term => {} }
}

fn describe_stt(cfg: &config::Config, p: &config::SttProfile) -> String {
    let model = p.model.as_deref().unwrap_or("worker default");
    match p.backend {
        config::SttBackend::Local => format!("local {} ({model})", cfg.stt_url),
        config::SttBackend::Hosted => format!("hosted {} ({model})", cfg.stt_api_base),
    }
}
