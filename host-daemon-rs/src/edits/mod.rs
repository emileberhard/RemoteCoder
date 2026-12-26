mod book;
mod content;
mod folders;
mod git;
mod owner;
mod patch;
mod shared;
mod store;
#[cfg(test)]
mod tests;

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::SystemTime;

use anyhow::{Context, Result};
use serde_json::Value;
use tokio::sync::{mpsc, oneshot};
use tokio_util::sync::CancellationToken;

pub(crate) use book::{Moment, Work};
pub(crate) use owner::Surroundings;
pub(crate) use shared::{Position, SharedPage, Source};
pub(crate) use store::{Review, TurnEdits};

use crate::turns::TurnKey;
use book::Book;
use owner::{Event, Owner};
use store::Store;

const MAXIMUM_EVENTS: usize = 4096;
const MAXIMUM_PAGE_BYTES: usize = 512 * 1024;
const START_SLACK_NANOSECONDS: Moment = 100_000_000;

pub(crate) struct Edits {
    directory: Option<PathBuf>,
    events: mpsc::Sender<(Moment, Event)>,
    received: Mutex<Option<mpsc::Receiver<(Moment, Event)>>>,
    lost: Arc<AtomicBool>,
    reader: Arc<Mutex<Option<Store>>>,
}

fn moment() -> Moment {
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_nanos().cast_signed())
}

fn remove_superseded(directory: &Path) -> Result<()> {
    match std::fs::remove_dir_all(directory) {
        Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
            Err(error).with_context(|| format!("failed to remove {}", directory.display()))
        }
        _ => Ok(()),
    }
}

impl Edits {
    pub(crate) fn new(state: Option<&Path>) -> Self {
        let directory = state.map(|state| state.join("turn-edits"));
        let (events, received) = mpsc::channel(MAXIMUM_EVENTS);
        Self {
            received: Mutex::new(directory.is_some().then_some(received)),
            directory,
            events,
            lost: Arc::default(),
            reader: Arc::default(),
        }
    }

    pub(crate) async fn run(
        &self,
        surroundings: impl Surroundings,
        shutdown: CancellationToken,
    ) -> Result<()> {
        let Some(directory) = self.directory.clone() else {
            return Ok(());
        };
        let received = self.received.lock().expect("edit events poisoned").take();
        let received = received.context("edits are already followed")?;
        let home = PathBuf::from(std::env::var_os("HOME").context("HOME is not set")?);
        let book = tokio::task::spawn_blocking(move || {
            remove_superseded(&directory.with_file_name("shell-edits"))?;
            Ok::<_, anyhow::Error>(Book::new(Store::open(&directory)?, home))
        })
        .await??;
        Owner::new(book, surroundings, Arc::clone(&self.lost))
            .run(received, shutdown)
            .await
    }

    fn send(&self, at: Moment, event: Event) {
        if let Err(mpsc::error::TrySendError::Full(_)) = self.events.try_send((at, event))
            && !self.lost.swap(true, Ordering::AcqRel)
        {
            tracing::warn!("too many agent events to follow every edit");
        }
    }

    pub(crate) fn turn_started(&self, turn: TurnKey, folder: Option<PathBuf>) {
        self.send(moment(), Event::TurnStarted { turn, folder });
    }

    pub(crate) fn turn_ended(&self, turn: TurnKey) {
        self.send(moment(), Event::TurnEnded { turn });
    }

    pub(crate) fn work_started(
        &self,
        turn: TurnKey,
        folder: Option<PathBuf>,
        item: String,
        work: Work,
        started_at_ms: Option<i64>,
    ) {
        let started = started_at_ms.map_or(Moment::MAX, |at| Moment::from(at) * 1_000_000);
        self.send(
            moment().min(started) - START_SLACK_NANOSECONDS,
            Event::WorkStarted {
                turn,
                folder,
                item,
                work,
            },
        );
    }

    pub(crate) fn work_ended(&self, turn: TurnKey, item: String, background: Option<String>) {
        self.send(
            moment(),
            Event::WorkEnded {
                turn,
                item,
                background,
            },
        );
    }

    pub(crate) fn background(&self, thread: String, running: HashSet<String>, stopped: bool) {
        self.send(
            moment(),
            Event::Background {
                thread,
                running,
                stopped,
            },
        );
    }

    pub(crate) fn forget(&self, thread: String) {
        self.send(moment(), Event::Forgotten { thread });
    }

    async fn read<T: Send + 'static>(
        &self,
        work: impl FnOnce(&mut Store) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let directory = self.directory()?;
        let reader = Arc::clone(&self.reader);
        tokio::task::spawn_blocking(move || {
            let mut reader = reader.lock().expect("edit reader poisoned");
            if reader.is_none() {
                *reader = Some(Store::open(&directory)?);
            }
            work(reader.as_mut().expect("open edit record"))
        })
        .await?
    }

    pub(crate) async fn project(&self, thread: &str, page: &mut Value, budget: usize) -> bool {
        let Some(entries) = page.get_mut("data").and_then(Value::as_array_mut) else {
            return false;
        };
        let mut turns: Vec<String> = Vec::new();
        for turn in entries.iter().filter_map(|entry| entry["turnId"].as_str()) {
            if !turns.iter().any(|known| known == turn) {
                turns.push(turn.to_owned());
            }
        }
        if self.directory.is_none() || turns.is_empty() {
            return false;
        }
        let thread = thread.to_owned();
        let summaries = self
            .read(move |store| store.summaries(&thread, turns, MAXIMUM_PAGE_BYTES))
            .await;
        let mut summaries = match summaries {
            Ok(summaries) => summaries,
            Err(error) => {
                tracing::warn!(error = %format!("{error:#}"), "history goes without its edits");
                return false;
            }
        };
        if summaries.is_empty()
            || !crate::wire::json::encoded_len_at_most(page, budget - MAXIMUM_PAGE_BYTES)
                .is_ok_and(|length| length.is_some())
        {
            return false;
        }
        for entry in page["data"].as_array_mut().into_iter().flatten() {
            if let Some(summary) = entry["turnId"]
                .as_str()
                .and_then(|turn| summaries.remove(turn))
            {
                entry["rcTurnEdits"] = summary;
            }
        }
        true
    }

    pub(crate) async fn current(&self, thread: String) -> Result<(TurnKey, Moment)> {
        let (current, answer) = oneshot::channel();
        self.ask(Event::Asked { thread, current }).await?;
        Ok(answer.await?)
    }

    pub(crate) async fn receive(
        &self,
        turn: TurnKey,
        began: Moment,
        source: Source,
        page: Option<SharedPage>,
    ) -> Result<()> {
        let (kept, answer) = oneshot::channel();
        self.ask(Event::Received {
            turn,
            began,
            source,
            page,
            kept,
        })
        .await?;
        Ok(answer.await?)
    }

    async fn ask(&self, event: Event) -> Result<()> {
        self.directory()?;
        self.events
            .send((moment(), event))
            .await
            .map_err(|_| anyhow::anyhow!("edits are no longer recorded"))
    }

    pub(crate) async fn position(&self, thread: String, host: String) -> Result<Option<Position>> {
        self.read(move |store| store.position(&thread, &host)).await
    }

    pub(crate) async fn shared(
        &self,
        threads: Vec<String>,
        after: i64,
        since_ms: i64,
        working: bool,
    ) -> Result<SharedPage> {
        self.read(move |store| store.shared(&threads, after, since_ms, working))
            .await
    }

    pub(crate) async fn review(&self, thread: String, turn: Option<String>) -> Result<Review> {
        let directory = self.directory()?;
        tokio::task::spawn_blocking(move || {
            Store::open(&directory)?.review(&thread, turn.as_deref())
        })
        .await?
    }

    fn directory(&self) -> Result<PathBuf> {
        self.directory
            .clone()
            .context("this gateway keeps no record of edits")
    }
}
