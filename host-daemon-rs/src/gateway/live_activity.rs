use super::turn_state::active_tasks_live_activity_snapshot;
use super::{ActiveTasksLiveActivitySnapshot, Gateway};
use crate::conversation_marks::{Marks, ThreadMarks};
use crate::push::{
    AttentionReason, AttentionRow, Freshness, LiveActivityContent, MAX_ROWS, PeerOutcome,
    PeerReport, RunningRow, SourceProjection, attention_title,
};
use crate::storage::private_state;
use crate::wire::cluster::AgentAddress;
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::watch;
use tracing::warn;

const COALESCE_WINDOW: Duration = Duration::from_millis(250);
const TITLE_READ_TIMEOUT: Duration = Duration::from_secs(2);
const MAX_FINISHED_TURNS: usize = 32;
const MAX_REFERENCED_THREADS: usize = 32;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct FinishedTurn {
    pub turn_id: String,
    pub started_at: i64,
    pub completed_at: i64,
}

impl FinishedTurn {
    fn is_unread(&self, marks: Option<&ThreadMarks>, read_baseline: i64) -> bool {
        let seen = marks
            .and_then(|marks| marks.seen_through)
            .unwrap_or(i64::MIN);
        marks.is_some_and(|marks| marks.marked_unread)
            || marks.is_none_or(|marks| marks.purpose.is_none())
                && read_baseline.max(seen) < self.completed_at
                && seen <= self.started_at
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(transparent)]
pub(super) struct FinishedTurns(Option<BTreeMap<String, FinishedTurn>>);

impl Default for FinishedTurns {
    fn default() -> Self {
        Self(Some(BTreeMap::new()))
    }
}

impl FinishedTurns {
    pub(super) fn path(turn_state: &Path) -> PathBuf {
        turn_state.with_file_name("live-activity-finished-turns.json")
    }

    pub(super) async fn load(path: &Path) -> Self {
        let owned = path.to_owned();
        let parsed = tokio::task::spawn_blocking(move || -> Result<Self> {
            match private_state::read_bounded(&owned, 256 * 1024)
                .map_err(|error| anyhow::anyhow!("{error:?}"))?
            {
                Some(bytes) => {
                    let turns: Self =
                        serde_json::from_slice(&bytes).context("parsing finished turns")?;
                    turns.known()?;
                    Ok(turns)
                }
                None => Ok(Self::default()),
            }
        })
        .await
        .context("finished-turn reader failed")
        .and_then(|result| result);
        parsed.unwrap_or_else(|error| {
            warn!(error = %format!("{error:#}"), path = %path.display(), "finished turns unavailable; preserving state");
            Self(None)
        })
    }

    pub(super) fn is_available(&self) -> bool {
        self.0.is_some()
    }

    fn known(&self) -> Result<&BTreeMap<String, FinishedTurn>> {
        self.0
            .as_ref()
            .context("Live Activity completion state unavailable")
    }

    pub(super) fn record(&mut self, thread: &str, turn: FinishedTurn) {
        let Some(turns) = self.0.as_mut() else { return };
        turns.insert(thread.to_owned(), turn);
        if turns.len() > MAX_FINISHED_TURNS
            && let Some(oldest) = turns
                .iter()
                .min_by_key(|(_, turn)| turn.completed_at)
                .map(|(thread, _)| thread.clone())
        {
            turns.remove(&oldest);
        }
    }

    pub(super) fn note_started(&mut self, thread: &str, turn_id: &str) {
        if let Some(turns) = self.0.as_mut()
            && turns
                .get(thread)
                .is_some_and(|finished| finished.turn_id != turn_id)
        {
            turns.remove(thread);
        }
    }

    pub(super) fn remove(&mut self, thread: &str) -> bool {
        self.0
            .as_mut()
            .is_some_and(|turns| turns.remove(thread).is_some())
    }
}

impl ActiveTasksLiveActivitySnapshot {
    fn by_chat(&self, chat: impl Fn(&str) -> String) -> Result<Self> {
        let mut running = BTreeMap::new();
        for (thread, &started_at) in &self.running {
            let earliest = running.entry(chat(thread)).or_insert(started_at);
            *earliest = started_at.min(*earliest);
        }
        let mut finished: BTreeMap<String, FinishedTurn> = BTreeMap::new();
        for (thread, turn) in self.finished.known()? {
            let newest = finished.entry(chat(thread)).or_insert_with(|| turn.clone());
            if turn.completed_at > newest.completed_at {
                *newest = turn.clone();
            }
        }
        Ok(Self {
            running,
            finished: FinishedTurns(Some(finished)),
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Moment {
    Running(i64),
    Finished(Option<i64>),
}

impl Moment {
    fn title_fields(self) -> &'static [&'static str] {
        match self {
            Self::Running(_) => &["name"],
            Self::Finished(_) => &["name", "preview"],
        }
    }
}

type Titles = HashMap<String, (Moment, Option<String>)>;

fn asked_since_read(asked_at_ms: i64, marks: Option<&ThreadMarks>, read_baseline: i64) -> bool {
    let seen = marks
        .and_then(|marks| marks.seen_through)
        .unwrap_or(i64::MIN);
    asked_at_ms.div_euclid(1000) > read_baseline.max(seen)
}

fn header_title(header: &Value, moment: Moment) -> Option<String> {
    moment
        .title_fields()
        .iter()
        .filter_map(|field| header[field].as_str())
        .map(str::trim)
        .find(|title| !title.is_empty())
        .map(attention_title)
}

fn source_projection(
    snapshot: &ActiveTasksLiveActivitySnapshot,
    marks: &Marks,
    latest_questions: &BTreeMap<String, i64>,
    owners: &HashMap<String, String>,
    remote_parents: &HashMap<String, AgentAddress>,
    ancestry: BTreeMap<String, String>,
) -> Result<SourceProjection> {
    let running_roots: BTreeMap<String, String> = snapshot
        .running
        .keys()
        .filter_map(|thread| Some((thread.clone(), owners.get(thread)?.clone())))
        .collect();
    let running: BTreeSet<&String> = running_roots.values().collect();
    let mut started: BTreeMap<&String, i64> = BTreeMap::new();
    for (thread, root) in &running_roots {
        if !remote_parents.contains_key(root) {
            let started_at = snapshot.running[thread];
            let earliest = started.entry(root).or_insert(started_at);
            *earliest = started_at.min(*earliest);
        }
    }
    let mut running_rows: Vec<_> = started
        .into_iter()
        .map(|(root, started_at)| RunningRow {
            host_id: None,
            thread_id: root.clone(),
            title: None,
            started_at,
        })
        .collect();
    running_rows.sort_by(RunningRow::newest_first);
    running_rows.truncate(MAX_ROWS);
    let mut attention: Vec<_> = snapshot
        .finished
        .known()?
        .iter()
        .filter(|(thread, turn)| {
            owners.get(*thread) == Some(*thread)
                && !remote_parents.contains_key(*thread)
                && !running.contains(thread)
                && turn.is_unread(marks.threads.get(*thread), marks.read_baseline)
        })
        .map(|(thread, turn)| {
            let completed_at = turn.completed_at;
            let asked = latest_questions.get(thread).is_some_and(|&asked_at_ms| {
                asked_since_read(asked_at_ms, marks.threads.get(thread), marks.read_baseline)
            });
            AttentionRow {
                host_id: None,
                thread_id: thread.clone(),
                title: None,
                reason: if asked {
                    AttentionReason::Question {
                        completed_at: Some(completed_at),
                    }
                } else {
                    AttentionReason::FinishedUnread { completed_at }
                },
            }
        })
        .collect();
    attention.sort_by(AttentionRow::attention_order);
    let attention_count = attention.len();
    attention.truncate(MAX_ROWS);
    let ancestry: BTreeMap<String, String> = ancestry
        .into_iter()
        .filter(|(thread, _)| !running_roots.contains_key(thread))
        .collect();
    let remote_parents: BTreeMap<String, AgentAddress> = running
        .iter()
        .copied()
        .chain(ancestry.values())
        .filter_map(|root| Some((root.clone(), remote_parents.get(root)?.clone())))
        .collect();
    let local_trees = running
        .iter()
        .filter(|root| !remote_parents.contains_key(**root))
        .count();
    let remote_trees: BTreeSet<&AgentAddress> = running
        .iter()
        .filter_map(|root| remote_parents.get(*root))
        .collect();
    Ok(SourceProjection {
        content: LiveActivityContent {
            active_task_count: local_trees + remote_trees.len(),
            running: running_rows,
            attention,
            attention_count,
        },
        running_roots,
        ancestry,
        remote_parents,
    })
}

impl Gateway {
    pub(super) async fn start_live_activity(self: &Arc<Self>) {
        let restored = active_tasks_live_activity_snapshot(&*self.core.lock().await);
        let (live_activity_tx, live_activity_rx) = watch::channel(restored);
        *self.apns_live_activity_tx.lock().await = Some(live_activity_tx);
        let live_activity_task = {
            let gw = Arc::clone(self);
            let task_gw = Arc::clone(&gw);
            tokio::spawn(
                task_gw.run_task_logged("apns_live_activity_loop", async move {
                    gw.apns_live_activity_loop(live_activity_rx).await
                }),
            )
        };
        *self.apns_live_activity_task.lock().await = Some(live_activity_task);
    }

    pub(super) fn invalidate_live_activity_title(&self, thread: Option<&str>) {
        let mut pending = self
            .live_activity_title_invalidations
            .lock()
            .expect("Live Activity title invalidations poisoned");
        match (pending.as_mut(), thread) {
            (Some(threads), Some(thread))
                if threads.len() < MAX_FINISHED_TURNS || threads.contains(thread) =>
            {
                threads.insert(thread.to_owned());
            }
            _ => *pending = None,
        }
    }

    pub(super) async fn refresh_live_activity(&self) {
        let snapshot = active_tasks_live_activity_snapshot(&*self.core.lock().await);
        self.publish_live_activity(snapshot).await;
    }

    pub(super) async fn publish_live_activity(&self, snapshot: ActiveTasksLiveActivitySnapshot) {
        if let Some(tx) = self.apns_live_activity_tx.lock().await.as_ref() {
            tx.send_replace(snapshot);
        }
    }

    pub(super) async fn forget_finished_turn(&self, thread: &str) {
        if !self.core.lock().await.finished_turns.remove(thread) {
            return;
        }
        if let Err(error) = self.commit_turn_state().await {
            warn!(%error, "failed to persist finished turns");
        }
        self.refresh_live_activity().await;
    }

    pub(crate) fn receive_peer_live_activity(
        &self,
        host: &str,
        client: u64,
        report: Result<Option<SourceProjection>, String>,
    ) -> PeerOutcome {
        self.apns.receive_peer_live_activity(host, client, report)
    }

    pub(crate) fn peer_live_activity_closed(&self, host: &str, client: u64) {
        if !self.is_draining() {
            self.apns.peer_live_activity_closed(host, client);
        }
    }

    pub(crate) fn retain_live_activity_peers(&self, members: &BTreeSet<String>) {
        self.apns.retain_live_activity_peers(members);
    }

    pub(crate) fn peer_live_activity_reports(&self) -> watch::Receiver<Option<PeerReport>> {
        self.apns.peer_live_activity_reports()
    }

    pub(super) async fn fleet_live_activity(&self, params: Value) -> Result<Value> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct Request {
            hosts: Vec<String>,
        }
        let Request { hosts } = serde_json::from_value(params)?;
        let hosts = crate::devices::fleet_hosts(hosts)?;
        let local_host = self.host_identity().await?.host_id;
        Ok(json!(
            self.apns.fleet_live_activity_snapshot(&hosts, &local_host)
        ))
    }

    async fn local_host_id(&self) -> Option<String> {
        self.host_identity()
            .await
            .ok()
            .map(|identity| identity.host_id)
    }

    pub(super) async fn apns_live_activity_loop(
        &self,
        rx: watch::Receiver<ActiveTasksLiveActivitySnapshot>,
    ) {
        tokio::join!(
            self.project_live_activity_loop(rx),
            self.broadcast_live_activity_loop(),
            self.fleet_live_activity_loop(),
            self.referenced_threads_loop()
        );
    }

    async fn referenced_threads_loop(&self) {
        let mut changes = self.apns.referenced_thread_changes();
        while changes.changed().await.is_ok() {
            self.refresh_live_activity().await;
        }
    }

    async fn fleet_live_activity_loop(&self) {
        let mut changes = self.apns.fleet_live_activity_changes();
        while changes.changed().await.is_ok() {
            let revision = *changes.borrow_and_update();
            self.apns
                .publish_fleet_live_activity(self.local_host_id().await.as_deref())
                .await;
            if let Err(error) = self.broadcast_json_or_drop(
                &json!({"method":"daemon/liveActivity/fleet/changed","params":{
                    "epoch": self.apns.live_activity_epoch(),
                    "revision": revision,
                }}),
                crate::observability::journal::Source::Gateway,
            ) {
                warn!(%error, "fleet Live Activity broadcast failed");
            }
        }
    }

    async fn broadcast_live_activity_loop(&self) {
        let mut updates = self.apns.live_activity_updates();
        updates.mark_changed();
        while updates.changed().await.is_ok() {
            let snapshot = updates.borrow_and_update().clone();
            if let Err(error) = self.broadcast_json_or_drop(
                &json!({"method":"daemon/liveActivity/changed","params":snapshot}),
                crate::observability::journal::Source::Gateway,
            ) {
                warn!(%error, "Live Activity snapshot broadcast failed");
            }
        }
    }

    async fn project_live_activity_loop(
        &self,
        mut rx: watch::Receiver<ActiveTasksLiveActivitySnapshot>,
    ) {
        let mut titles = HashMap::new();
        rx.mark_changed();
        let mut retrying = false;
        loop {
            if retrying {
                tokio::select! {
                    changed = rx.changed() => { if changed.is_err() { break } }
                    _ = tokio::time::sleep(Duration::from_secs(3)) => {}
                }
            } else if rx.changed().await.is_err() {
                break;
            }
            tokio::time::sleep(COALESCE_WINDOW).await;
            let snapshot = rx.borrow_and_update().clone();
            let invalidations = {
                let mut pending = self
                    .live_activity_title_invalidations
                    .lock()
                    .expect("Live Activity title invalidations poisoned");
                pending.replace(Default::default())
            };
            match invalidations {
                Some(threads) => {
                    for thread in threads {
                        titles.remove(&self.public_thread(&thread));
                    }
                }
                None => titles.clear(),
            }
            let probe = rx.clone();
            let projection = tokio::select! {
                biased;
                changed = rx.changed() => {
                    if changed.is_err() { break; }
                    rx.mark_changed();
                    continue;
                }
                projection = self.live_activity_content(&snapshot, &mut titles) => projection,
            };
            let is_current = || matches!(rx.has_changed(), Ok(false));
            if !is_current() {
                continue;
            }
            let local_host = self.local_host_id().await;
            match projection {
                Ok(projection) => {
                    retrying = false;
                    self.apns
                        .report_live_activity_if_current(
                            local_host.as_deref(),
                            projection,
                            Freshness::new(move || matches!(probe.has_changed(), Ok(false))),
                        )
                        .await;
                }
                Err(error) => {
                    if !retrying {
                        warn!(error = %format!("{error:#}"), "Live Activity content unavailable");
                    }
                    retrying = true;
                    self.apns
                        .mark_live_activity_unavailable_if_current(
                            local_host.as_deref(),
                            is_current,
                        )
                        .await;
                }
            }
        }
    }

    async fn referenced_ancestry(
        &self,
        snapshot: &ActiveTasksLiveActivitySnapshot,
        remote_parents: &mut HashMap<String, AgentAddress>,
    ) -> Result<BTreeMap<String, String>> {
        let local_host = self.host_identity().await?.host_id;
        let referenced: Vec<String> = self
            .apns
            .referenced_threads()
            .into_iter()
            .filter(|address| {
                address.host_id == local_host && !snapshot.running.contains_key(&address.thread_id)
            })
            .map(|address| address.thread_id)
            .take(MAX_REFERENCED_THREADS)
            .collect();
        let chats: Vec<String> = referenced
            .iter()
            .map(|thread| self.public_thread(thread))
            .collect();
        let roots = self.agent_service().thread_roots(&chats).await;
        let mut ancestry = BTreeMap::new();
        for (thread, chat) in referenced.into_iter().zip(&chats) {
            let Some(root) = roots.get(chat).cloned() else {
                continue;
            };
            if let Some(parents) = self
                .agent_service()
                .remote_parents(std::iter::once(&root))
                .await
            {
                remote_parents.extend(parents);
                ancestry.insert(thread, root);
            }
        }
        Ok(ancestry)
    }

    async fn live_activity_content(
        &self,
        snapshot: &ActiveTasksLiveActivitySnapshot,
        titles: &mut Titles,
    ) -> Result<SourceProjection> {
        let snapshot = &snapshot.by_chat(|thread| self.public_thread(thread))?;
        anyhow::ensure!(
            self.claude_recovery_complete().await?,
            "Live Activity Claude recovery unavailable"
        );
        let marks = self.marks.read(crate::time::unix_seconds() as i64).await?;
        let latest_questions = self.latest_chat_questions().await;
        let threads: Vec<String> = snapshot
            .running
            .keys()
            .chain(snapshot.finished.known()?.keys())
            .cloned()
            .collect();
        let owners = self.agent_service().thread_roots(&threads).await;
        anyhow::ensure!(
            threads.iter().all(|thread| owners.contains_key(thread)),
            "Live Activity ancestry unavailable"
        );
        let mut remote_parents = self
            .agent_service()
            .remote_parents(owners.values())
            .await
            .context("Live Activity ancestry unavailable")?;
        let ancestry = self
            .referenced_ancestry(snapshot, &mut remote_parents)
            .await?;
        let mut projection = source_projection(
            snapshot,
            &marks,
            &latest_questions,
            &owners,
            &remote_parents,
            ancestry,
        )?;
        self.title_rows(&mut projection.content, titles).await;
        Ok(projection)
    }

    async fn latest_chat_questions(&self) -> BTreeMap<String, i64> {
        let mut questions = BTreeMap::new();
        for (thread, asked_at_ms) in self.questions.latest_pending_questions().await {
            let chat = self.public_thread(&thread);
            if self.question_thread(&chat).await.as_ref() == Ok(&thread) {
                questions.insert(chat, asked_at_ms);
            }
        }
        questions
    }

    async fn title_rows(&self, content: &mut LiveActivityContent, titles: &mut Titles) {
        let shown: HashMap<String, Moment> = content
            .running
            .iter()
            .map(|row| (row.thread_id.clone(), Moment::Running(row.started_at)))
            .chain(content.attention.iter().map(|row| {
                (
                    row.thread_id.clone(),
                    Moment::Finished(row.reason.completed_at()),
                )
            }))
            .collect();
        titles.retain(|thread, (moment, _)| shown.get(thread) == Some(moment));
        let reads = shown
            .iter()
            .filter(|(thread, _)| !titles.contains_key(*thread))
            .map(|(thread, &moment)| async move {
                (
                    thread,
                    moment,
                    self.live_activity_title(thread, moment).await,
                )
            });
        for (thread, moment, title) in futures_util::future::join_all(reads).await {
            match title {
                Ok(title) => {
                    titles.insert(thread.clone(), (moment, title));
                }
                Err(error) => {
                    warn!(%error, thread_id = %thread, "Live Activity title unavailable");
                }
            }
        }
        let title = |thread: &str| titles.get(thread).and_then(|(_, title)| title.clone());
        for row in &mut content.running {
            row.title = title(&row.thread_id);
        }
        for row in &mut content.attention {
            row.title = title(&row.thread_id);
        }
    }

    async fn live_activity_title(&self, chat: &str, moment: Moment) -> Result<Option<String>> {
        let response = tokio::time::timeout(TITLE_READ_TIMEOUT, self.review_header(chat))
            .await
            .context("the chat's header took too long")??;
        Ok(header_title(&response["thread"], moment))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::conversation_marks::Purpose;

    const BASELINE: i64 = 1_000;

    fn turn(started_at: i64, completed_at: i64) -> FinishedTurn {
        FinishedTurn {
            turn_id: "turn".into(),
            started_at,
            completed_at,
        }
    }

    fn seen(through: i64) -> ThreadMarks {
        ThreadMarks {
            seen_through: Some(through),
            ..ThreadMarks::default()
        }
    }

    fn marks(threads: impl IntoIterator<Item = (&'static str, ThreadMarks)>) -> Marks {
        Marks {
            schema_version: 2,
            revision: 1,
            read_baseline: BASELINE,
            threads: threads
                .into_iter()
                .map(|(thread, marks)| (thread.to_owned(), marks))
                .collect(),
        }
    }

    fn snapshot(
        running: &[&str],
        finished: &[(&str, FinishedTurn)],
    ) -> ActiveTasksLiveActivitySnapshot {
        let mut turns = FinishedTurns::default();
        for (thread, turn) in finished {
            turns.record(thread, turn.clone());
        }
        ActiveTasksLiveActivitySnapshot {
            running: running
                .iter()
                .map(|thread| ((*thread).to_owned(), 1_100))
                .collect(),
            finished: turns,
        }
    }

    fn attention_content(
        snapshot: &ActiveTasksLiveActivitySnapshot,
        marks: &Marks,
        latest_questions: &BTreeMap<String, i64>,
        owners: &HashMap<String, String>,
    ) -> Result<LiveActivityContent> {
        source_projection(
            snapshot,
            marks,
            latest_questions,
            owners,
            &HashMap::new(),
            BTreeMap::new(),
        )
        .map(|projection| projection.content)
    }

    fn rows(content: &LiveActivityContent) -> Vec<(&str, AttentionReason)> {
        content
            .attention
            .iter()
            .map(|row| (row.thread_id.as_str(), row.reason))
            .collect()
    }

    #[test]
    fn a_finished_turn_is_read_once_a_mark_covers_its_completion_or_passes_its_start() {
        let finished = turn(1_100, 1_200);
        assert!(finished.is_unread(None, BASELINE));
        assert!(finished.is_unread(Some(&seen(1_050)), BASELINE));
        assert!(!finished.is_unread(Some(&seen(1_200)), BASELINE));
        assert!(!finished.is_unread(None, 1_200));
        assert!(
            !finished.is_unread(Some(&seen(1_150)), BASELINE),
            "a Claude transcript completion before the gateway's still marks this turn read"
        );
        assert!(
            finished.is_unread(Some(&seen(1_100)), BASELINE),
            "a predecessor that completed in the second this turn started is not this turn"
        );
    }

    #[test]
    fn marked_unread_wins_and_purposed_threads_are_never_unread_on_their_own() {
        let finished = turn(1_100, 1_200);
        let purposed = ThreadMarks {
            purpose: Some(Purpose::Automation),
            ..ThreadMarks::default()
        };
        assert!(!finished.is_unread(Some(&purposed), BASELINE));
        let marked = ThreadMarks {
            marked_unread: true,
            ..seen(1_300)
        };
        assert!(finished.is_unread(Some(&marked), 1_300));
    }

    #[test]
    fn rows_are_unread_finished_roots_that_are_not_running() {
        let snapshot = snapshot(
            &["running", "child"],
            &[
                ("read", turn(1_100, 1_250)),
                ("older", turn(1_100, 1_200)),
                ("newer", turn(1_100, 1_300)),
                ("parent", turn(1_100, 1_400)),
                ("delegated", turn(1_100, 1_500)),
            ],
        );
        let owners = [
            ("child".to_owned(), "parent".to_owned()),
            ("delegated".to_owned(), "older".to_owned()),
        ]
        .into_iter()
        .chain(
            ["running", "read", "older", "newer", "parent", "asking"]
                .map(|thread| (thread.to_owned(), thread.to_owned())),
        )
        .collect::<HashMap<_, _>>();
        let questions = BTreeMap::from([
            ("read".to_owned(), 1_260_000),
            ("asking".to_owned(), 1_260_000),
        ]);
        let content = attention_content(
            &snapshot,
            &marks([("read", seen(1_250))]),
            &questions,
            &owners,
        )
        .unwrap();

        assert_eq!(content.active_task_count, 2);
        assert_eq!(content.attention_count, 2);
        assert_eq!(
            rows(&content),
            vec![
                (
                    "newer",
                    AttentionReason::FinishedUnread {
                        completed_at: 1_300
                    }
                ),
                (
                    "older",
                    AttentionReason::FinishedUnread {
                        completed_at: 1_200
                    }
                ),
            ]
        );
        assert!(content.attention.iter().all(|row| row.host_id.is_none()));
    }

    #[test]
    fn remote_parented_trees_count_once_by_their_parent_and_never_add_rows() {
        let snapshot = snapshot(
            &["child-a", "child-b", "local"],
            &[("child-done", turn(1_100, 1_300))],
        );
        let owners = HashMap::from([
            ("child-a".into(), "child-a".into()),
            ("child-b".into(), "child-b".into()),
            ("child-done".into(), "child-done".into()),
            ("local".into(), "local".into()),
        ]);
        let parent = AgentAddress {
            host_id: "ffffffff-0000-4000-8000-000000000001".into(),
            thread_id: "idle-parent".into(),
        };
        let remote = HashMap::from([
            ("child-a".to_owned(), parent.clone()),
            ("child-b".to_owned(), parent.clone()),
            ("child-done".to_owned(), parent.clone()),
        ]);
        let projection = source_projection(
            &snapshot,
            &marks([]),
            &BTreeMap::new(),
            &owners,
            &remote,
            BTreeMap::new(),
        )
        .unwrap();
        assert_eq!(projection.content.active_task_count, 2);
        assert_eq!(projection.content.attention_count, 0);
        assert_eq!(
            projection.remote_parents,
            BTreeMap::from([
                ("child-a".to_owned(), parent.clone()),
                ("child-b".to_owned(), parent),
            ])
        );
    }

    #[test]
    fn an_idle_thread_a_peer_names_as_parent_reports_its_ancestry_without_counting() {
        let snapshot = snapshot(&["local"], &[]);
        let owners = HashMap::from([("local".into(), "local".into())]);
        let parent = AgentAddress {
            host_id: "ffffffff-0000-4000-8000-000000000001".into(),
            thread_id: "running-root".into(),
        };
        let remote = HashMap::from([("idle-root".to_owned(), parent.clone())]);
        let projection = source_projection(
            &snapshot,
            &marks([]),
            &BTreeMap::new(),
            &owners,
            &remote,
            BTreeMap::from([
                ("idle-child".to_owned(), "idle-root".to_owned()),
                ("local".to_owned(), "local".to_owned()),
            ]),
        )
        .unwrap();
        assert_eq!(projection.content.active_task_count, 1);
        assert_eq!(
            projection.ancestry,
            BTreeMap::from([("idle-child".to_owned(), "idle-root".to_owned())])
        );
        assert_eq!(
            projection.remote_parents,
            BTreeMap::from([("idle-root".to_owned(), parent)])
        );
    }

    #[test]
    fn a_question_marks_an_unread_row_only_when_asked_after_the_read_point() {
        let snapshot = snapshot(
            &[],
            &[
                ("fresh", turn(1_100, 1_300)),
                ("same-second", turn(1_100, 1_250)),
                ("stale", turn(1_100, 1_200)),
            ],
        );
        let owners = ["fresh", "same-second", "stale"]
            .map(|thread| (thread.to_owned(), thread.to_owned()))
            .into_iter()
            .collect::<HashMap<_, _>>();
        let questions = BTreeMap::from([
            ("fresh".to_owned(), 1_200_000),
            ("same-second".to_owned(), 1_050_900),
            ("stale".to_owned(), 1_000_000),
        ]);
        let content = attention_content(
            &snapshot,
            &marks([("same-second", seen(1_050)), ("stale", seen(1_050))]),
            &questions,
            &owners,
        )
        .unwrap();
        assert_eq!(
            rows(&content),
            vec![
                (
                    "fresh",
                    AttentionReason::Question {
                        completed_at: Some(1_300)
                    }
                ),
                (
                    "same-second",
                    AttentionReason::FinishedUnread {
                        completed_at: 1_250
                    }
                ),
                (
                    "stale",
                    AttentionReason::FinishedUnread {
                        completed_at: 1_200
                    }
                ),
            ]
        );
    }

    #[tokio::test]
    async fn unavailable_ancestry_of_running_or_finished_work_makes_the_projection_unavailable() {
        let gateway = crate::test_support::TestGateway::new();
        for (thread, available) in [("known", true), ("unknown", false)] {
            gateway.agents.parents.lock().await.insert(
                thread.into(),
                super::super::agent_gateway::ParentSnapshot {
                    at: std::time::Instant::now(),
                    parent: None,
                    remote_parent: None,
                    available,
                },
            );
        }
        for (running, finished) in [("unknown", "known"), ("known", "unknown")] {
            let error = gateway
                .live_activity_content(
                    &snapshot(&[running], &[(finished, turn(1_100, 1_300))]),
                    &mut HashMap::new(),
                )
                .await
                .unwrap_err();
            assert_eq!(error.to_string(), "Live Activity ancestry unavailable");
        }
    }

    #[tokio::test]
    async fn review_regression_unreadable_finished_state_stays_unavailable_and_untouched() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("finished.json");
        let bytes = b"{unfinished";
        std::fs::write(&path, bytes).unwrap();
        let finished = FinishedTurns::load(&path).await;
        let gateway = crate::test_support::TestGateway::new();
        let snapshot = ActiveTasksLiveActivitySnapshot {
            running: BTreeMap::new(),
            finished,
        };
        assert!(
            gateway
                .live_activity_content(&snapshot, &mut HashMap::new())
                .await
                .is_err()
        );
        assert_eq!(std::fs::read(&path).unwrap(), bytes);
    }

    #[test]
    fn the_oldest_finished_turn_is_evicted_beyond_the_bound() {
        let mut turns = FinishedTurns::default();
        for index in 0..=MAX_FINISHED_TURNS as i64 {
            turns.record(&format!("thread-{index}"), turn(index, 100 - index));
        }
        assert_eq!(turns.known().unwrap().len(), MAX_FINISHED_TURNS);
        assert!(
            !turns
                .known()
                .unwrap()
                .contains_key(&format!("thread-{MAX_FINISHED_TURNS}"))
        );
    }

    #[test]
    fn a_title_prefers_the_name_then_the_first_prompt() {
        let finished = Moment::Finished(None);
        assert_eq!(
            header_title(
                &json!({"name":" Live Activity ","preview":"first"}),
                finished
            ),
            Some("Live Activity".into())
        );
        let unnamed = json!({"name":null,"preview":"first prompt"});
        assert_eq!(
            header_title(&unnamed, finished),
            Some("first prompt".into())
        );
        assert_eq!(header_title(&unnamed, Moment::Running(0)), None);
        assert_eq!(
            header_title(&json!({"name":"","preview":" "}), finished),
            None
        );
    }

    #[test]
    fn members_of_one_chat_project_as_that_chat() {
        let mut native = snapshot(
            &["member-a", "member-b", "other"],
            &[
                ("member-a", turn(1_100, 1_300)),
                ("member-b", turn(1_200, 1_250)),
            ],
        );
        native.running.insert("member-b".into(), 1_050);
        let projected = native
            .by_chat(|thread| {
                if thread.starts_with("member-") {
                    "chat".into()
                } else {
                    thread.into()
                }
            })
            .unwrap();
        assert_eq!(
            projected.running,
            BTreeMap::from([("chat".into(), 1_050), ("other".into(), 1_100)])
        );
        assert_eq!(
            projected.finished.known().unwrap(),
            &BTreeMap::from([("chat".into(), turn(1_100, 1_300))])
        );
    }

    #[test]
    fn running_rows_are_the_newest_local_trees_started_by_their_earliest_turn() {
        let mut snapshot = snapshot(&[], &[]);
        snapshot.running = [
            ("root", 1_400),
            ("child", 1_300),
            ("idle-roots-child", 1_350),
            ("newest", 1_500),
            ("oldest", 1_000),
            ("remote", 1_600),
        ]
        .map(|(thread, started_at)| (thread.to_owned(), started_at))
        .into();
        let owners = [
            ("root", "root"),
            ("child", "root"),
            ("idle-roots-child", "idle"),
            ("newest", "newest"),
            ("oldest", "oldest"),
            ("remote", "remote"),
        ]
        .map(|(thread, root)| (thread.to_owned(), root.to_owned()))
        .into();
        let remote = HashMap::from([(
            "remote".to_owned(),
            AgentAddress {
                host_id: "ffffffff-0000-4000-8000-000000000001".into(),
                thread_id: "parent".into(),
            },
        )]);
        let content = source_projection(
            &snapshot,
            &marks([]),
            &BTreeMap::new(),
            &owners,
            &remote,
            BTreeMap::new(),
        )
        .unwrap()
        .content;
        assert_eq!(content.active_task_count, 5);
        assert_eq!(
            content
                .running
                .iter()
                .map(|row| (row.thread_id.as_str(), row.started_at))
                .collect::<Vec<_>>(),
            [("newest", 1_500), ("idle", 1_350), ("root", 1_300)]
        );
    }
}

#[cfg(test)]
mod startup_tests {
    use super::*;

    fn probe_gateway(
        probe: &crate::test_support::LiveActivityProbe,
        settings: crate::providers::claude::settings::ClaudeSettings,
        path: PathBuf,
    ) -> Arc<Gateway> {
        Gateway::construct_with_apns(
            super::super::GatewayConstruction {
                user_name: None,
                codex: Arc::new(crate::providers::codex::daemon::CodexAppServer::new(
                    "/bin/true".into(),
                    HashMap::new(),
                )),
                claude_settings: settings,
                journal: crate::observability::journal::Journal::disabled(),
                session_catalog: super::super::sessions::CatalogConfig::fixture(
                    path.with_file_name("catalog-fixture"),
                ),
                turn_state_path: Some(path),
                recovery_path: None,
                call_delivery: None,
                external_auth: None,
                external_providers: None,
                conversation_search_provider: None,
                external_activity:
                    crate::activity::external::ExternalActivity::fixture_without_sessions(),
            },
            probe.service.clone(),
        )
    }

    #[tokio::test]
    async fn review_followup_settled_claude_recovery_waits_for_ledger_ingress() {
        use crate::providers::claude::{
            ClaudeSupervisor,
            restart::{
                self,
                test_support::{SESSION, StubClaude, THREAD},
            },
        };
        let stub = StubClaude::new();
        let path = stub.turn_state_path();
        restart::Store::beside(&path)
            .write(
                &restart::Journal::capture(
                    None,
                    vec![stub.item(SESSION, restart::ItemStatus::Captured)],
                    None,
                )
                .unwrap(),
            )
            .unwrap();
        let probe = crate::test_support::LiveActivityProbe::new(None).await;
        let gateway = probe_gateway(
            &probe,
            crate::providers::claude::settings::ClaudeSettings {
                enabled: true,
                ..stub.settings.clone()
            },
            path,
        );
        let (sender, notifications) = tokio::sync::mpsc::channel(256);
        let agent = ClaudeSupervisor::new(
            gateway.claude_settings.clone(),
            sender,
            crate::observability::journal::Journal::disabled(),
            crate::agents::mcp::McpTokens::default(),
        );
        gateway.set_claude_agent(agent.clone());
        gateway.mark_listening();
        gateway
            .claude_restart
            .recover(
                Some(agent.clone()),
                gateway.listening.subscribe(),
                &HashMap::new(),
            )
            .await;
        assert!(!gateway.claude_restart.has_pending().await.unwrap());
        agent.stop_all().await;
        assert_eq!(agent.active_turn_count().await, 0);
        gateway
            .marks
            .update(
                vec![crate::conversation_marks::Change::MarkUnread {
                    thread_id: THREAD.into(),
                }],
                crate::time::unix_seconds() as i64,
            )
            .await
            .unwrap();
        gateway.spawn_claude_restart_recovery(HashMap::new()).await;
        let initial = active_tasks_live_activity_snapshot(&*gateway.core.lock().await);
        let unavailable = gateway
            .live_activity_content(&initial, &mut HashMap::new())
            .await
            .is_err();
        let (sender, mut observed) = watch::channel(initial);
        *gateway.apns_live_activity_tx.lock().await = Some(sender);
        gateway.agents.parents.lock().await.insert(
            THREAD.into(),
            super::super::agent_gateway::ParentSnapshot {
                at: std::time::Instant::now(),
                parent: None,
                remote_parent: None,
                available: true,
            },
        );
        let owner = gateway.clone();
        let ingress =
            tokio::spawn(async move { owner.claude_notification_loop(notifications).await });
        let resumed = tokio::time::timeout(
            Duration::from_secs(30),
            observed.wait_for(|snapshot| {
                gateway
                    .claude_recovery_ready
                    .load(std::sync::atomic::Ordering::Acquire)
                    && snapshot
                        .finished
                        .known()
                        .is_ok_and(|finished| finished.contains_key(THREAD))
            }),
        )
        .await
        .unwrap()
        .unwrap()
        .clone();
        let content = gateway
            .live_activity_content(&resumed, &mut HashMap::new())
            .await
            .unwrap();
        ingress.abort();
        agent.stop_all().await;
        assert!(unavailable);
        assert_eq!(content.content.active_task_count, 0);
        assert_eq!(content.content.attention_count, 1);
    }

    #[tokio::test]
    async fn pending_or_unreadable_claude_recovery_makes_the_projection_unavailable() {
        use crate::providers::claude::restart::{
            self,
            test_support::{SESSION, StubClaude},
        };
        for unreadable in [false, true] {
            let stub = StubClaude::new();
            let path = stub.turn_state_path();
            let journal = restart::Journal::capture(
                None,
                vec![stub.item(SESSION, restart::ItemStatus::Captured)],
                None,
            )
            .unwrap();
            restart::Store::beside(&path).write(&journal).unwrap();
            if unreadable {
                std::fs::write(path.with_file_name("claude-restart-recovery.json"), b"{").unwrap();
            }
            let probe = crate::test_support::LiveActivityProbe::new(None).await;
            let gateway = probe_gateway(&probe, stub.settings.clone(), path);
            gateway
                .claude_recovery_ready
                .store(true, std::sync::atomic::Ordering::Release);
            let snapshot = active_tasks_live_activity_snapshot(&*gateway.core.lock().await);
            let error = gateway
                .live_activity_content(&snapshot, &mut HashMap::new())
                .await
                .unwrap_err();
            assert_eq!(
                error.to_string() == "Live Activity Claude recovery unavailable",
                !unreadable,
                "{error:#}"
            );
        }
    }

    #[tokio::test]
    async fn review_followup_a_new_turn_supersedes_an_empty_projection_waiting_for_ancestry() {
        let settings = crate::providers::claude::settings::ClaudeSettings::isolated_for_test();
        let directory = tempfile::tempdir().unwrap();
        let probe = crate::test_support::LiveActivityProbe::new(None).await;
        let gateway = probe_gateway(
            &probe,
            settings.settings.clone(),
            directory.path().join("turn-state.json"),
        );
        probe
            .service
            .report_live_activity(
                None,
                SourceProjection {
                    content: LiveActivityContent {
                        active_task_count: 2,
                        ..LiveActivityContent::default()
                    },
                    ..SourceProjection::default()
                },
            )
            .await;
        gateway.core.lock().await.finished_turns.record(
            "019e0b6a-b5cb-7b62-bd89-4c58f82fd1a5",
            FinishedTurn {
                turn_id: "old".into(),
                started_at: 10,
                completed_at: 20,
            },
        );
        gateway.agents.parents.lock().await.insert(
            "019e0b6a-b5cb-7b62-bd89-4c58f82fd1a6".into(),
            super::super::agent_gateway::ParentSnapshot {
                at: std::time::Instant::now(),
                parent: None,
                remote_parent: None,
                available: true,
            },
        );
        let mut updates = probe.service.live_activity_updates();
        let mut control = crate::test_support::FakeControl::attach(&gateway, 32).await;
        let (sender, receiver) = watch::channel(active_tasks_live_activity_snapshot(
            &*gateway.core.lock().await,
        ));
        *gateway.apns_live_activity_tx.lock().await = Some(sender);
        let owner = gateway.clone();
        let task = tokio::spawn(async move { owner.project_live_activity_loop(receiver).await });
        let request: Value = serde_json::from_str(
            &tokio::time::timeout(Duration::from_secs(30), control.requests.recv())
                .await
                .unwrap()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(request["method"], "thread/read");
        gateway.handle_control_text(json!({"method":"turn/started","params":{"threadId":"019e0b6a-b5cb-7b62-bd89-4c58f82fd1a5","turn":{"id":"new","status":"inProgress"}}}).to_string(), crate::gateway::tests::CONTROL).await;
        let mut read = request;
        let answer_reads = async {
            loop {
                gateway.handle_control_text(json!({"id":read["id"],"result":{"thread":{"id":"019e0b6a-b5cb-7b62-bd89-4c58f82fd1a5","parentThreadId":"019e0b6a-b5cb-7b62-bd89-4c58f82fd1a6","source":"cli"}}}).to_string(), crate::gateway::tests::CONTROL).await;
                read = serde_json::from_str(&control.requests.recv().await.unwrap()).unwrap();
            }
        };
        tokio::select! {
            () = answer_reads => {}
            published = updates.wait_for(|update| {
                update
                    .as_ref()
                    .is_some_and(|update| update.content.active_task_count == 1)
            }) => assert!(published.is_ok()),
        }
        let requests = probe.requests.lock().unwrap().clone();
        task.abort();
        gateway.questions.stop().await;
        assert!(
            requests.iter().all(|request| request["event"] != "end"),
            "{requests:?}"
        );
    }

    #[tokio::test]
    async fn a_previously_valid_host_projection_becomes_unavailable_when_its_source_fails() {
        let gateway = crate::test_support::TestGateway::new();
        gateway
            .apns
            .report_live_activity(None, SourceProjection::default())
            .await;
        gateway.core.lock().await.finished_turns = FinishedTurns(None);
        let mut updates = gateway.apns.live_activity_updates();
        gateway.start_live_activity().await;
        let changed = tokio::time::timeout(Duration::from_secs(30), updates.changed()).await;
        let observed = updates.borrow().clone();
        let task = gateway.apns_live_activity_task.lock().await.take();
        if let Some(task) = task {
            task.abort();
        }
        assert!(changed.is_ok());
        assert!(observed.is_none());
    }

    #[tokio::test]
    async fn review_regression_startup_publishes_restored_finished_turns_without_an_event() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("turn-state.json");
        let gateway = crate::test_support::TestGateway::with_codex(
            Arc::new(crate::providers::codex::daemon::CodexAppServer::new(
                "/bin/true".into(),
                HashMap::new(),
            )),
            Some(path.clone()),
        );
        let mut finished = FinishedTurns::default();
        finished.record(
            "root",
            FinishedTurn {
                turn_id: "done".into(),
                started_at: 10,
                completed_at: 20,
            },
        );
        private_state::write_json(&FinishedTurns::path(&path), &finished).unwrap();
        gateway.load_turn_state().await.unwrap();
        gateway
            .marks
            .update(
                vec![crate::conversation_marks::Change::MarkUnread {
                    thread_id: "root".into(),
                }],
                20,
            )
            .await
            .unwrap();
        gateway.agents.parents.lock().await.insert(
            "root".into(),
            super::super::agent_gateway::ParentSnapshot {
                at: std::time::Instant::now(),
                parent: None,
                remote_parent: None,
                available: true,
            },
        );
        let mut updates = gateway.apns.live_activity_updates();
        gateway.start_live_activity().await;
        let result = tokio::time::timeout(Duration::from_secs(30), updates.changed()).await;
        let observed = updates.borrow().clone();
        let task = gateway.apns_live_activity_task.lock().await.take();
        if let Some(task) = task {
            task.abort();
        }
        assert!(result.is_ok());
        let observed = observed.unwrap();
        assert_eq!(observed.content.attention_count, 1);
        assert_eq!(observed.content.attention[0].thread_id, "root");
    }
}
