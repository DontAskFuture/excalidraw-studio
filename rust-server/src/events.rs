use std::convert::Infallible;
use std::fs;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::task::{Context, Poll};
use std::time::Duration;

use axum::extract::State;
use axum::response::sse::{Event, KeepAlive, Sse};
use futures_core::Stream;
use serde::{Deserialize, Serialize};
use tokio::sync::broadcast;

use crate::models::now_epoch_secs;
use crate::storage::{atomic_write_json, Storage};
use crate::AppState;

static EVENT_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StudioEvent {
    pub event_id: String,
    pub kind: String,
    #[serde(default)]
    pub project: Option<String>,
    #[serde(default)]
    pub scene: Option<String>,
    pub source: String,
    #[serde(default)]
    pub client_id: Option<String>,
    pub updated_at: u64,
}

#[derive(Clone)]
pub struct EventBus {
    tx: broadcast::Sender<StudioEvent>,
    storage: Storage,
}

impl EventBus {
    pub fn new(storage: Storage) -> Self {
        let (tx, _) = broadcast::channel(128);
        Self { tx, storage }
    }

    pub fn receiver_count(&self) -> usize {
        self.tx.receiver_count()
    }

    pub fn subscribe(&self) -> broadcast::Receiver<StudioEvent> {
        self.tx.subscribe()
    }

    fn event_file_path(&self) -> PathBuf {
        self.storage.current_data_dir().join(".studio_event.json")
    }

    /// Publishes an event both in-process (immediate SSE push) and to `<data_dir>/.studio_event.json`
    /// so external stdio `--mcp` processes wake live browser tabs connected to the HTTP server.
    pub fn emit(
        &self,
        kind: &str,
        project: Option<&str>,
        scene: Option<&str>,
        source: &str,
        client_id: Option<&str>,
    ) {
        let seq = EVENT_SEQ.fetch_add(1, Ordering::Relaxed);
        let now = now_epoch_secs();
        let ev = StudioEvent {
            event_id: format!("{}-{now}-{seq}", std::process::id()),
            kind: kind.to_string(),
            project: project.map(str::to_string),
            scene: scene.map(str::to_string),
            source: source.to_string(),
            client_id: client_id.map(str::to_string),
            updated_at: now,
        };
        let _ = atomic_write_json(&self.event_file_path(), &ev, false);
        let _ = self.tx.send(ev);
    }

    /// Spawns a low-overhead watcher that only polls `.studio_event.json` while at least one
    /// browser SSE client is connected (`receiver_count() > 0`), forwarding mutations written
    /// by standalone stdio `--mcp` processes into the live SSE broadcast channel.
    pub fn spawn_cross_process_watcher(self) {
        tokio::spawn(async move {
            let own_pid_prefix = format!("{}-", std::process::id());
            let mut last_event_id = String::new();
            let mut interval = tokio::time::interval(Duration::from_millis(400));
            loop {
                interval.tick().await;
                if self.receiver_count() == 0 {
                    continue;
                }
                let path = self.event_file_path();
                let Ok(bytes) = fs::read(&path) else {
                    continue;
                };
                let Ok(ev) = serde_json::from_slice::<StudioEvent>(&bytes) else {
                    continue;
                };
                if ev.event_id == last_event_id {
                    continue;
                }
                last_event_id = ev.event_id.clone();
                if ev.event_id.starts_with(&own_pid_prefix) {
                    continue;
                }
                let _ = self.tx.send(ev);
            }
        });
    }
}

struct BroadcastSseStream {
    rx: Option<broadcast::Receiver<StudioEvent>>,
    recv_fut: Option<
        Pin<
            Box<
                dyn std::future::Future<
                        Output = (
                            broadcast::Receiver<StudioEvent>,
                            Result<StudioEvent, broadcast::error::RecvError>,
                        ),
                    > + Send,
            >,
        >,
    >,
}

impl BroadcastSseStream {
    fn new(rx: broadcast::Receiver<StudioEvent>) -> Self {
        Self {
            rx: Some(rx),
            recv_fut: None,
        }
    }
}

impl Stream for BroadcastSseStream {
    type Item = Result<Event, Infallible>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        loop {
            if self.recv_fut.is_none() {
                let Some(mut rx) = self.rx.take() else {
                    return Poll::Ready(None);
                };
                self.recv_fut = Some(Box::pin(async move {
                    let res = rx.recv().await;
                    (rx, res)
                }));
            }

            let fut = self.recv_fut.as_mut().unwrap();
            match fut.as_mut().poll(cx) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready((rx, res)) => {
                    self.rx = Some(rx);
                    self.recv_fut = None;
                    match res {
                        Ok(ev) => {
                            let data = serde_json::to_string(&ev).unwrap_or_else(|_| "{}".to_string());
                            return Poll::Ready(Some(Ok(Event::default().event("studio").data(data))));
                        }
                        Err(broadcast::error::RecvError::Lagged(_)) => continue,
                        Err(broadcast::error::RecvError::Closed) => return Poll::Ready(None),
                    }
                }
            }
        }
    }
}

/// `GET /api/events` — Server-Sent Events stream pushing real-time MCP and multi-tab workspace updates.
pub async fn http_events(
    State(state): State<AppState>,
) -> Sse<impl Stream<Item = Result<Event, Infallible>>> {
    let rx = state.events.subscribe();
    Sse::new(BroadcastSseStream::new(rx)).keep_alive(
        KeepAlive::new()
            .interval(Duration::from_secs(15))
            .text("ping"),
    )
}
