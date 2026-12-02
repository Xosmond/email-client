//! One watcher task per enabled account; start/stop/restart on API changes,
//! and the per-account state reported by `GET /v1/status`.

use crate::App;
use chrono::{DateTime, Utc};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use tokio::task::JoinHandle;
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WatchState {
    Idle,
    Polling,
    Connecting,
    Backoff,
    AuthError,
    Disabled,
}

impl WatchState {
    pub fn as_str(self) -> &'static str {
        match self {
            WatchState::Idle => "idle",
            WatchState::Polling => "polling",
            WatchState::Connecting => "connecting",
            WatchState::Backoff => "backoff",
            WatchState::AuthError => "auth_error",
            WatchState::Disabled => "disabled",
        }
    }
}

#[derive(Debug, Clone)]
pub struct AccountStatus {
    pub state: WatchState,
    pub since: DateTime<Utc>,
    pub detail: Option<String>,
}

#[derive(Default)]
pub struct Supervisor {
    tasks: Mutex<HashMap<Uuid, JoinHandle<()>>>,
    status: Mutex<HashMap<Uuid, AccountStatus>>,
}

impl Supervisor {
    pub fn new() -> Supervisor {
        Supervisor::default()
    }

    /// Updates an account's state; `since` only moves when the state changes.
    pub fn set_status(&self, id: Uuid, state: WatchState, detail: Option<String>) {
        let mut map = self.status.lock().unwrap();
        match map.get_mut(&id) {
            Some(s) if s.state == state => s.detail = detail,
            _ => {
                map.insert(
                    id,
                    AccountStatus {
                        state,
                        since: Utc::now(),
                        detail,
                    },
                );
            }
        }
    }

    pub fn status(&self, id: Uuid) -> Option<AccountStatus> {
        self.status.lock().unwrap().get(&id).cloned()
    }

    pub fn running(&self) -> usize {
        self.tasks.lock().unwrap().values().filter(|h| !h.is_finished()).count()
    }

    /// Boot: start a watcher for every enabled account.
    pub async fn start_all(app: &Arc<App>) -> Result<usize, sqlx::Error> {
        let accounts = crate::db::list_accounts(&app.pool).await?;
        let mut n = 0;
        for a in accounts {
            if a.enabled {
                app.supervisor.spawn(app, a.id);
                n += 1;
            } else {
                app.supervisor.set_status(a.id, WatchState::Disabled, None);
            }
        }
        Ok(n)
    }

    /// After a PUT: (re)start or mark disabled according to the stored row.
    pub fn restart(&self, app: &Arc<App>, id: Uuid, enabled: bool) {
        if enabled {
            self.spawn(app, id);
        } else {
            self.abort(id);
            self.set_status(id, WatchState::Disabled, None);
        }
    }

    /// After a DELETE.
    pub fn stop(&self, id: Uuid) {
        self.abort(id);
        self.status.lock().unwrap().remove(&id);
    }

    pub fn stop_all(&self) {
        for (_, h) in self.tasks.lock().unwrap().drain() {
            h.abort();
        }
    }

    fn spawn(&self, app: &Arc<App>, id: Uuid) {
        let mut tasks = self.tasks.lock().unwrap();
        if let Some(old) = tasks.remove(&id) {
            old.abort();
        }
        self.set_status(id, WatchState::Connecting, None);
        let handle = tokio::spawn(crate::watcher::run(app.clone(), id));
        tasks.insert(id, handle);
    }

    fn abort(&self, id: Uuid) {
        if let Some(h) = self.tasks.lock().unwrap().remove(&id) {
            h.abort();
        }
    }
}
