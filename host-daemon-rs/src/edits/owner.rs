use std::collections::{HashMap, HashSet};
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

use super::book::{Ancestor, Book, Checked, Ended, Fence, Moment, Outcome, Work};
use super::git::{Leash, Leashing};
use super::shared::{SharedPage, Source};
use super::store::TurnEdits;
use crate::turns::TurnKey;

const CHECK_LIMIT: Duration = Duration::from_secs(2);
const SHUTDOWN_LIMIT: Duration = Duration::from_secs(2);
const PUBLICATION_INTERVAL: Duration = Duration::from_secs(2);
const REST_FACTOR: u32 = 3;
const SETTLING: Duration = Duration::from_secs(1);

pub(crate) trait Surroundings: Send + Sync + 'static {
    fn ancestors(&self, thread: &str) -> impl Future<Output = Vec<Ancestor>> + Send;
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
        folder: Option<PathBuf>,
        item: String,
        ended: Ended,
    },
    AgentWorked {
        thread: String,
        item: String,
        ended: Ended,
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
        source: Source,
        page: SharedPage,
        kept: oneshot::Sender<Result<()>>,
    },
    Gathered {
        turn: TurnKey,
        missed: Option<Vec<String>>,
    },
    Settle {
        threads: Vec<String>,
        settled: oneshot::Sender<()>,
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
    postponed: HashSet<PathBuf>,
    rested_at: Instant,
    unpublished: HashMap<TurnKey, Instant>,
    published: HashMap<TurnKey, Instant>,
    ending: HashSet<TurnKey>,
    gathering: HashSet<TurnKey>,
    waiting: Vec<(Vec<String>, oneshot::Sender<()>)>,
}

impl<S: Surroundings> Owner<S> {
    pub(super) fn new(book: Book, surroundings: S, lost: Arc<AtomicBool>) -> Self {
        Self {
            book: Some(book),
            surroundings,
            lost,
            due: IndexSet::new(),
            postponed: HashSet::new(),
            rested_at: Instant::now(),
            unpublished: HashMap::new(),
            published: HashMap::new(),
            ending: HashSet::new(),
            gathering: HashSet::new(),
            waiting: Vec::new(),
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
                        self.check(Self::fence()).await;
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
                let settled = Fence {
                    settled_before: Moment::MAX,
                    may_postpone: false,
                };
                self.check(settled).await;
            }
            for turn in std::mem::take(&mut self.gathering) {
                self.miss(turn, Vec::new()).await;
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

    fn fence() -> Fence {
        Fence {
            settled_before: super::moment() - SETTLING.as_nanos().cast_signed(),
            may_postpone: true,
        }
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
        let outcome = match event {
            Event::TurnStarted { turn, folder } => {
                let due = self
                    .book(move |book| book.begin_turn(&turn, folder, at))
                    .await;
                Ok(Outcome::due(due))
            }
            Event::TurnEnded { turn } => {
                self.ending.insert(turn.clone());
                let ended = turn.clone();
                let (current, outcome) = self
                    .book(move |book| (book.current(turn.thread_id()), book.end_turn(&turn, at)))
                    .await;
                if current.0 == ended {
                    self.gathering.insert(ended.clone());
                    self.surroundings.turn_ended(ended, current.1);
                }
                outcome
            }
            Event::WorkStarted {
                turn,
                folder,
                item,
                work,
            } => {
                let ancestors = self.surroundings.ancestors(turn.thread_id()).await;
                self.book(move |book| {
                    let due = book.resume_turn(&turn, folder, at);
                    let begun = book.begin_work(&turn, &item, work, &ancestors, at)?;
                    Ok(begun.and(due))
                })
                .await
            }
            Event::WorkEnded {
                turn,
                folder,
                item,
                mut ended,
            } => {
                ended.ancestors = self.surroundings.ancestors(turn.thread_id()).await;
                self.book(move |book| {
                    let due = book.resume_turn(&turn, folder, at);
                    Ok(book.end_work(&turn, &item, ended)?.and(due))
                })
                .await
            }
            Event::AgentWorked {
                thread,
                item,
                mut ended,
            } => {
                ended.ancestors = self.surroundings.ancestors(&thread).await;
                self.book(move |book| book.end_agent_work(&thread, &item, ended))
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
                Ok(Outcome::default())
            }
            Event::Received {
                turn,
                source,
                page,
                kept,
            } => {
                let ancestors = self.surroundings.ancestors(turn.thread_id()).await;
                let turns = self
                    .book(move |book| book.receive(&turn, &ancestors, &source, page))
                    .await;
                let (turns, received) = match turns {
                    Ok(turns) => (turns, Ok(())),
                    Err(error) => (HashSet::new(), Err(error)),
                };
                self.changed(Ok(turns));
                let _ = kept.send(received);
                Ok(Outcome::default())
            }
            Event::Gathered { turn, missed } => {
                self.gathering.remove(&turn);
                if let Some(hosts) = missed {
                    self.miss(turn, hosts).await;
                }
                Ok(Outcome::default())
            }
            Event::Settle { threads, settled } => {
                self.waiting.push((threads, settled));
                Ok(Outcome::default())
            }
            Event::Forgotten { thread } => {
                if let Err(error) = self.book(move |book| book.store.forget(&thread)).await {
                    tracing::warn!(error = %format!("{error:#}"), "a deleted conversation kept its edits");
                }
                Ok(Outcome::default())
            }
        };
        let touched = outcome.map(|outcome| {
            self.due.extend(outcome.due);
            outcome.touched
        });
        self.changed(touched);
        self.settle().await;
    }

    async fn miss(&mut self, turn: TurnKey, hosts: Vec<String>) {
        let ancestors = self.surroundings.ancestors(turn.thread_id()).await;
        let turns = self
            .book(move |book| {
                for host in hosts {
                    book.store.miss_host(turn.thread_id(), &host)?;
                }
                book.miss(&turn, &ancestors)
            })
            .await;
        self.changed(turns);
    }

    async fn check(&mut self, mut fence: Fence) {
        let Some(root) = self.due.shift_remove_index(0) else {
            return;
        };
        fence.may_postpone &= !self.postponed.remove(&root);
        let began = Instant::now();
        let leash = Leashing(Leash::default());
        let result = {
            let (root, held) = (root.clone(), leash.0.clone());
            let checking = self.book(move |book| book.check(&root, fence, &held));
            tokio::pin!(checking);
            match tokio::time::timeout(CHECK_LIMIT, &mut checking).await {
                Ok(result) => result,
                Err(_) => {
                    leash.0.expire();
                    checking.await
                }
            }
        };
        let mut rest = began.elapsed() * REST_FACTOR;
        match result {
            Ok(Checked::Postponed) => {
                self.due.insert(root.clone());
                self.postponed.insert(root);
                rest = rest.max(SETTLING);
            }
            Ok(Checked::Done { touched, again }) => {
                if again {
                    self.due.insert(root.clone());
                    self.postponed.insert(root);
                    rest = rest.max(SETTLING);
                }
                self.changed(Ok(touched));
            }
            Err(error) => self.changed(Err(error)),
        }
        self.settle().await;
        self.rested_at = Instant::now() + rest;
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
        self.waiting.retain(|(_, settled)| !settled.is_closed());
        if self.ending.is_empty() && self.waiting.is_empty() {
            return;
        }
        let ending = std::mem::take(&mut self.ending);
        let is_gathering = |threads: &[String]| {
            self.gathering
                .iter()
                .any(|turn| threads.iter().any(|id| id == turn.thread_id()))
        };
        let (gathering, waiting): (Vec<_>, Vec<_>) = std::mem::take(&mut self.waiting)
            .into_iter()
            .partition(|(threads, _)| is_gathering(threads));
        let (awaited, settled, waiting) = self
            .book(move |book| {
                let (awaited, settled): (HashSet<_>, HashSet<_>) = ending
                    .into_iter()
                    .partition(|turn| book.awaits(|credit| credit == turn));
                let waiting = waiting
                    .into_iter()
                    .filter_map(|(threads, settled)| {
                        let is_among =
                            |credit: &TurnKey| threads.iter().any(|id| id == credit.thread_id());
                        if book.awaits(is_among) {
                            return Some((threads, settled));
                        }
                        let _ = settled.send(());
                        None
                    })
                    .collect();
                (awaited, settled, waiting)
            })
            .await;
        self.ending = awaited;
        self.waiting = waiting;
        self.waiting.extend(gathering);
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
