use std::collections::{BTreeSet, HashMap, HashSet};
use std::future::Future;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use anyhow::Result;
use indexmap::IndexSet;
use tokio::sync::{mpsc, oneshot};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::book::{Book, Moment, Work};
use super::git::Leash;
use super::shared::{SharedPage, Source};
use super::store::TurnEdits;
use crate::turns::TurnKey;

const CHECK_LIMIT: Duration = Duration::from_secs(2);
const SHUTDOWN_LIMIT: Duration = Duration::from_secs(2);
const PUBLICATION_INTERVAL: Duration = Duration::from_secs(2);
const REST_FACTOR: u32 = 3;

pub(crate) trait Surroundings: Send + Sync + 'static {
    fn ancestors(&self, thread: &str) -> impl Future<Output = Vec<String>> + Send;
    fn publish(&self, thread: &str, edits: TurnEdits) -> impl Future<Output = ()> + Send;
    fn turn_ended(&self, turn: TurnKey, began_ms: i64);
}

pub(super) enum Event {
    TurnStarted {
        turn: TurnKey,
        folder: Option<PathBuf>,
    },
    TurnEnded {
        turn: TurnKey,
    },
    WorkStarted {
        turn: TurnKey,
        folder: Option<PathBuf>,
        item: String,
        work: Work,
    },
    WorkEnded {
        turn: TurnKey,
        item: String,
        background: Option<String>,
    },
    Background {
        thread: String,
        running: HashSet<String>,
        stopped: bool,
    },
    Asked {
        thread: String,
        current: oneshot::Sender<(TurnKey, i64)>,
    },
    Received {
        turn: TurnKey,
        began_ms: i64,
        source: Source,
        page: Option<SharedPage>,
        kept: oneshot::Sender<()>,
    },
    Forgotten {
        thread: String,
    },
}

pub(super) struct Owner<S> {
    book: Option<Book>,
    surroundings: S,
    lost: Arc<AtomicBool>,
    due: IndexSet<PathBuf>,
    rested_at: Instant,
    unpublished: HashMap<TurnKey, Instant>,
    published: HashMap<TurnKey, Instant>,
    ending: HashSet<TurnKey>,
}

impl<S: Surroundings> Owner<S> {
    pub(super) fn new(book: Book, surroundings: S, lost: Arc<AtomicBool>) -> Self {
        Self {
            book: Some(book),
            surroundings,
            lost,
            due: IndexSet::new(),
            rested_at: Instant::now(),
            unpublished: HashMap::new(),
            published: HashMap::new(),
            ending: HashSet::new(),
        }
    }

    pub(super) async fn run(
        mut self,
        mut events: mpsc::Receiver<(Moment, Event)>,
        shutdown: CancellationToken,
    ) -> Result<()> {
        loop {
            let check = (!self.due.is_empty()).then_some(self.rested_at);
            let wake = self.unpublished.values().copied().chain(check).min();
            tokio::select! {
                biased;
                () = shutdown.cancelled() => break,
                event = events.recv() => match event {
                    Some((at, event)) => self.take(at, event).await,
                    None => break,
                },
                () = tokio::time::sleep_until(wake.unwrap_or(self.rested_at)), if wake.is_some() => {
                    if check.is_some_and(|at| at <= Instant::now()) {
                        self.check().await;
                    }
                    self.publish().await;
                }
            }
        }
        events.close();
        let finish = async {
            while let Some((at, event)) = events.recv().await {
                self.take(at, event).await;
            }
            while !self.due.is_empty() {
                self.check().await;
            }
            self.unpublished
                .values_mut()
                .for_each(|at| *at = Instant::now());
            self.publish().await;
        };
        if tokio::time::timeout(SHUTDOWN_LIMIT, finish).await.is_err() {
            tracing::warn!("stopped before every edit was recorded");
        }
        Ok(())
    }

    async fn book<T: Send + 'static>(
        &mut self,
        work: impl FnOnce(&mut Book) -> T + Send + 'static,
    ) -> T {
        let mut book = self.book.take().expect("edit record");
        let (book, result) = tokio::task::spawn_blocking(move || {
            let result = work(&mut book);
            (book, result)
        })
        .await
        .expect("edit record worker");
        self.book = Some(book);
        result
    }

    async fn take(&mut self, at: Moment, event: Event) {
        if self.lost.swap(false, Ordering::AcqRel) {
            let turns = self.book(Book::lose_events).await;
            self.changed(turns);
        }
        let due = match event {
            Event::TurnStarted { turn, folder } => {
                self.book(move |book| book.begin_turn(&turn, folder, at))
                    .await
            }
            Event::TurnEnded { turn } => {
                self.ending.insert(turn.clone());
                let ended = turn.clone();
                let (current, due) = self
                    .book(move |book| (book.current(turn.thread_id()), book.end_turn(&turn, at)))
                    .await;
                if current.0 == ended {
                    self.surroundings.turn_ended(ended, current.1);
                }
                due
            }
            Event::WorkStarted {
                turn,
                folder,
                item,
                work,
            } => {
                let ancestors = self.surroundings.ancestors(turn.thread_id()).await;
                let begun = self
                    .book(move |book| {
                        if !book.follows(&turn) {
                            book.begin_turn(&turn, folder, at);
                        }
                        book.begin_work(&turn, &item, work, &ancestors, at)
                    })
                    .await;
                begun.unwrap_or_else(|error| {
                    tracing::warn!(error = %format!("{error:#}"), "could not record a command");
                    BTreeSet::new()
                })
            }
            Event::WorkEnded {
                turn,
                item,
                background,
            } => {
                self.book(move |book| book.end_work(turn.thread_id(), &item, background, at))
                    .await
            }
            Event::Background {
                thread,
                running,
                stopped,
            } => {
                self.book(move |book| book.background(&thread, running, stopped, at))
                    .await
            }
            Event::Asked { thread, current } => {
                let _ = current.send(self.book(move |book| book.current(&thread)).await);
                BTreeSet::new()
            }
            Event::Received {
                turn,
                began_ms,
                source,
                page,
                kept,
            } => {
                let ancestors = self.surroundings.ancestors(turn.thread_id()).await;
                let turns = self
                    .book(move |book| book.receive(&turn, began_ms, &ancestors, &source, page))
                    .await;
                self.changed(turns);
                let _ = kept.send(());
                BTreeSet::new()
            }
            Event::Forgotten { thread } => {
                if let Err(error) = self.book(move |book| book.store.forget(&thread)).await {
                    tracing::warn!(error = %format!("{error:#}"), "a deleted conversation kept its edits");
                }
                BTreeSet::new()
            }
        };
        self.due.extend(due);
        self.settle().await;
    }

    async fn check(&mut self) {
        let Some(root) = self.due.shift_remove_index(0) else {
            return;
        };
        let began = Instant::now();
        let leash = Leash::default();
        let result = {
            let held = leash.clone();
            let checking = self.book(move |book| book.check(&root, &held));
            tokio::pin!(checking);
            match tokio::time::timeout(CHECK_LIMIT, &mut checking).await {
                Ok(result) => result,
                Err(_) => {
                    leash.expire();
                    checking.await
                }
            }
        };
        self.changed(result);
        self.settle().await;
        self.rested_at = Instant::now() + began.elapsed() * REST_FACTOR;
    }

    fn changed(&mut self, turns: Result<HashSet<TurnKey>>) {
        match turns {
            Ok(turns) => {
                for turn in turns {
                    if turn.turn_id().is_empty() {
                        continue;
                    }
                    let at = self
                        .published
                        .get(&turn)
                        .map_or_else(Instant::now, |at| *at + PUBLICATION_INTERVAL);
                    self.unpublished.entry(turn).or_insert(at);
                }
            }
            Err(error) => {
                tracing::warn!(error = %format!("{error:#}"), "could not record edits");
            }
        }
    }

    async fn settle(&mut self) {
        if self.ending.is_empty() {
            return;
        }
        let ending = std::mem::take(&mut self.ending);
        let (waiting, settled): (HashSet<_>, HashSet<_>) = self
            .book(move |book| ending.into_iter().partition(|turn| book.awaits(turn)))
            .await;
        self.ending = waiting;
        for turn in settled {
            if let Some(at) = self.unpublished.get_mut(&turn) {
                *at = Instant::now();
            }
        }
    }

    async fn publish(&mut self) {
        let now = Instant::now();
        self.published
            .retain(|_, at| *at + PUBLICATION_INTERVAL > now);
        let due: Vec<_> = self
            .unpublished
            .extract_if(|_, at| *at <= now)
            .map(|(turn, _)| turn)
            .collect();
        for turn in due {
            self.published.insert(turn.clone(), now);
            let thread = turn.thread_id().to_owned();
            match self.book(move |book| book.store.publish(&turn)).await {
                Ok(Some(edits)) => self.surroundings.publish(&thread, edits).await,
                Ok(None) => {}
                Err(error) => {
                    tracing::warn!(error = %format!("{error:#}"), "could not summarize a turn's edits");
                }
            }
        }
    }
}
