use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, ensure};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use tokio::sync::Semaphore;

pub(crate) const SCHEMA_VERSION: u32 = 6;
pub(crate) const FILE_NAME: &str = "conversation-marks.v6.json";
const MAXIMUM_STORE_BYTES: u64 = 8 * 1024 * 1024;
const MAXIMUM_THREAD_ID_BYTES: usize = 512;
pub(crate) const MAXIMUM_CHANGES_PER_UPDATE: usize = 500;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Purpose {
    Probe,
    Automation,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum SettlementState {
    Settled,
    Active,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Settlement {
    pub state: SettlementState,
    pub through: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(crate) enum ChangesView {
    LastTurn {},
    Git {
        source: crate::changes::Source,
    },
    Since {
        turn_id: String,
        boundary: crate::changes::Boundary,
    },
}

impl ChangesView {
    fn validate(&self) -> Result<()> {
        match self {
            Self::LastTurn {} | Self::Git { .. } => Ok(()),
            Self::Since { turn_id, .. } => crate::changes::validate_turn_id(turn_id),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ThreadMarks {
    pub revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seen_through: Option<i64>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub marked_unread: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pinned: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub manual_name: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub purpose: Option<Purpose>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settlement: Option<Settlement>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub done_through: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub changes_view: Option<ChangesView>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub muted: bool,
}

impl ThreadMarks {
    fn is_empty(&self) -> bool {
        self.seen_through.is_none()
            && !self.marked_unread
            && !self.pinned
            && !self.manual_name
            && self.purpose.is_none()
            && self.settlement.is_none()
            && self.done_through.is_none()
            && self.changes_view.is_none()
            && !self.muted
    }

    fn mark_read_through(&mut self, through: i64) {
        self.marked_unread = false;
        if self.seen_through.is_none_or(|seen| through > seen) {
            self.seen_through = Some(through);
        }
    }
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub(crate) enum Change {
    MarkRead {
        thread_id: String,
        through: i64,
    },
    MarkUnread {
        thread_id: String,
    },
    MarkAllRead {
        through: i64,
    },
    Pin {
        thread_id: String,
    },
    Unpin {
        thread_id: String,
    },
    SetPurpose {
        thread_id: String,
        purpose: Purpose,
    },
    Settle {
        thread_id: String,
        through: i64,
    },
    Unsettle {
        thread_id: String,
        through: i64,
    },
    SetChangesView {
        thread_id: String,
        view: Option<ChangesView>,
    },
    Mute {
        thread_id: String,
    },
    Unmute {
        thread_id: String,
    },
}

impl Change {
    fn thread_id(&self) -> Option<&str> {
        match self {
            Self::MarkRead { thread_id, .. }
            | Self::MarkUnread { thread_id }
            | Self::Pin { thread_id }
            | Self::Unpin { thread_id }
            | Self::SetPurpose { thread_id, .. }
            | Self::Settle { thread_id, .. }
            | Self::Unsettle { thread_id, .. }
            | Self::SetChangesView { thread_id, .. }
            | Self::Mute { thread_id }
            | Self::Unmute { thread_id } => Some(thread_id),
            Self::MarkAllRead { .. } => None,
        }
    }

    fn validate(&self) -> Result<()> {
        if let Some(thread_id) = self.thread_id() {
            validate_thread_id(thread_id)?;
        }
        if let Self::SetChangesView {
            view: Some(view), ..
        } = self
        {
            view.validate()?;
        }
        Ok(())
    }
}

fn validate_thread_id(thread_id: &str) -> Result<()> {
    ensure!(
        !thread_id.is_empty()
            && thread_id.trim() == thread_id
            && thread_id.len() <= MAXIMUM_THREAD_ID_BYTES,
        "threadId must be nonempty, trimmed and at most {MAXIMUM_THREAD_ID_BYTES} bytes"
    );
    Ok(())
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Marks {
    pub schema_version: u32,
    pub revision: u64,
    pub read_baseline: i64,
    pub threads: BTreeMap<String, ThreadMarks>,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct TitleProtection {
    pub pinned: bool,
    pub purpose: bool,
    pub manual_name: bool,
}

impl TitleProtection {
    pub(crate) fn title_exclusion(self) -> Option<&'static str> {
        if self.purpose {
            Some("excludedPurpose")
        } else if self.manual_name {
            Some("manualName")
        } else {
            None
        }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Document {
    schema_version: u32,
    revision: u64,
    read_baseline: i64,
    threads: BTreeMap<String, ThreadMarks>,
}

impl Document {
    fn created(now: i64) -> Self {
        Self {
            schema_version: SCHEMA_VERSION,
            revision: 0,
            read_baseline: now,
            threads: BTreeMap::new(),
        }
    }

    fn snapshot(&self) -> Marks {
        Marks {
            schema_version: SCHEMA_VERSION,
            revision: self.revision,
            read_baseline: self.read_baseline,
            threads: self.threads.clone(),
        }
    }

    fn validate(&self) -> Result<()> {
        for (id, marks) in &self.threads {
            validate_thread_id(id)?;
            ensure!(
                marks.revision > 0 && marks.revision <= self.revision && !marks.is_empty(),
                "invalid conversation marks entry"
            );
            if let Some(view) = &marks.changes_view {
                view.validate()?;
            }
        }
        Ok(())
    }
}

struct Transition<'a> {
    document: &'a mut Document,
    revision: u64,
    touched: BTreeMap<String, ThreadMarks>,
    baseline_moved: bool,
}

impl<'a> Transition<'a> {
    fn new(document: &'a mut Document) -> Result<Self> {
        let revision = document
            .revision
            .checked_add(1)
            .context("conversation marks revision exhausted")?;
        Ok(Self {
            document,
            revision,
            touched: BTreeMap::new(),
            baseline_moved: false,
        })
    }

    fn update(&mut self, thread_id: &str, change: impl FnOnce(&mut ThreadMarks)) {
        let current = self
            .document
            .threads
            .get(thread_id)
            .cloned()
            .unwrap_or_default();
        let mut next = current.clone();
        change(&mut next);
        if next
            .seen_through
            .is_some_and(|seen| seen <= self.document.read_baseline)
        {
            next.seen_through = None;
        }
        if next == current {
            return;
        }
        next.revision = self.revision;
        if next.is_empty() {
            self.document.threads.remove(thread_id);
        } else {
            self.document
                .threads
                .insert(thread_id.to_string(), next.clone());
        }
        self.touched.insert(thread_id.to_string(), next);
    }

    fn apply(&mut self, change: Change, now: i64) {
        match change {
            Change::MarkRead { thread_id, through } => {
                self.update(&thread_id, |marks| marks.mark_read_through(through))
            }
            Change::MarkUnread { thread_id } => {
                self.update(&thread_id, |marks| marks.marked_unread = true)
            }
            Change::MarkAllRead { through } => {
                let through = through.min(now);
                if through > self.document.read_baseline {
                    self.document.read_baseline = through;
                    self.baseline_moved = true;
                }
                let affected: Vec<String> = self
                    .document
                    .threads
                    .iter()
                    .filter(|(_, marks)| {
                        marks.marked_unread
                            || marks
                                .seen_through
                                .is_some_and(|seen| seen <= self.document.read_baseline)
                    })
                    .map(|(id, _)| id.clone())
                    .collect();
                for thread_id in affected {
                    self.update(&thread_id, |marks| marks.marked_unread = false);
                }
            }
            Change::Pin { thread_id } => self.update(&thread_id, |marks| marks.pinned = true),
            Change::Unpin { thread_id } => self.update(&thread_id, |marks| marks.pinned = false),
            Change::SetPurpose { thread_id, purpose } => {
                self.update(&thread_id, |marks| marks.purpose = Some(purpose))
            }
            Change::Settle { thread_id, through } => self.update(&thread_id, |marks| {
                marks.mark_read_through(through);
                marks.pinned = false;
                marks.settlement = Some(Settlement {
                    state: SettlementState::Settled,
                    through,
                });
            }),
            Change::Unsettle { thread_id, through } => self.update(&thread_id, |marks| {
                marks.done_through = None;
                marks.settlement = Some(Settlement {
                    state: SettlementState::Active,
                    through,
                });
            }),
            Change::SetChangesView { thread_id, view } => {
                self.update(&thread_id, |marks| marks.changes_view = view)
            }
            Change::Mute { thread_id } => self.update(&thread_id, |marks| marks.muted = true),
            Change::Unmute { thread_id } => self.update(&thread_id, |marks| marks.muted = false),
        }
    }

    fn finish(self) -> (Option<Marks>, bool) {
        let changed = !self.touched.is_empty() || self.baseline_moved;
        if changed {
            self.document.revision = self.revision;
        }
        let delta = Marks {
            schema_version: SCHEMA_VERSION,
            revision: self.document.revision,
            read_baseline: self.document.read_baseline,
            threads: self.touched,
        };
        (changed.then_some(delta), changed)
    }
}

pub(crate) fn validate(changes: &[Change]) -> Result<()> {
    ensure!(
        !changes.is_empty() && changes.len() <= MAXIMUM_CHANGES_PER_UPDATE,
        "an update carries 1 to {MAXIMUM_CHANGES_PER_UPDATE} changes"
    );
    for change in changes {
        change.validate()?;
    }
    Ok(())
}

#[derive(Clone)]
pub(crate) struct ConversationMarksStore {
    directory: Option<PathBuf>,
    admission: Arc<Semaphore>,
}

impl ConversationMarksStore {
    pub(crate) fn new(directory: Option<PathBuf>) -> Self {
        Self {
            directory,
            admission: Arc::new(Semaphore::new(1)),
        }
    }

    pub(crate) async fn read(&self, now: i64) -> Result<Marks> {
        self.transaction(now, |document, created| Ok((document.snapshot(), created)))
            .await
    }

    pub(crate) async fn update(&self, changes: Vec<Change>, now: i64) -> Result<Option<Marks>> {
        validate(&changes)?;
        self.transaction(now, move |document, created| {
            let mut transition = Transition::new(document)?;
            for change in changes {
                transition.apply(change, now);
            }
            let (delta, changed) = transition.finish();
            Ok((delta, changed || created))
        })
        .await
    }

    pub(crate) async fn forget(&self, thread_id: String, now: i64) -> Result<Option<Marks>> {
        validate_thread_id(&thread_id)?;
        self.transaction(now, move |document, created| {
            let mut transition = Transition::new(document)?;
            transition.update(&thread_id, |marks| {
                *marks = ThreadMarks {
                    revision: marks.revision,
                    ..ThreadMarks::default()
                }
            });
            let (delta, changed) = transition.finish();
            Ok((delta, changed || created))
        })
        .await
    }

    pub(crate) async fn record_done(
        &self,
        thread_id: String,
        through: Option<i64>,
        now: i64,
    ) -> Result<Option<Marks>> {
        validate_thread_id(&thread_id)?;
        self.transaction(now, move |document, created| {
            let marks = document.threads.get(&thread_id);
            if marks.is_some_and(|marks| {
                marks.pinned
                    || marks.purpose.is_some()
                    || through.is_some_and(|through| {
                        matches!(marks.settlement, Some(Settlement {
                            state: SettlementState::Active, through: active,
                        }) if active >= through)
                    })
            }) {
                return Ok((None, created));
            }
            let mut transition = Transition::new(document)?;
            transition.update(&thread_id, |marks| marks.done_through = through);
            let (delta, changed) = transition.finish();
            Ok((delta, changed || created))
        })
        .await
    }

    pub(crate) async fn title_protection(
        &self,
        thread_id: String,
        now: i64,
    ) -> Result<TitleProtection> {
        self.transaction(now, move |document, created| {
            let marks = document.threads.get(&thread_id);
            Ok((
                TitleProtection {
                    pinned: marks.is_some_and(|mark| mark.pinned),
                    purpose: marks.is_some_and(|mark| mark.purpose.is_some()),
                    manual_name: marks.is_some_and(|mark| mark.manual_name),
                },
                created,
            ))
        })
        .await
    }

    pub(crate) async fn is_muted(&self, thread_id: String, now: i64) -> Result<bool> {
        if self.directory.is_none() {
            return Ok(false);
        }
        self.transaction(now, move |document, created| {
            Ok((
                document
                    .threads
                    .get(&thread_id)
                    .is_some_and(|marks| marks.muted),
                created,
            ))
        })
        .await
    }

    pub(crate) async fn clear_manual_name(
        &self,
        thread_id: String,
        now: i64,
    ) -> Result<Option<Marks>> {
        self.transaction(now, move |document, created| {
            let mut transition = Transition::new(document)?;
            transition.update(&thread_id, |marks| marks.manual_name = false);
            let (delta, changed) = transition.finish();
            Ok((delta, changed || created))
        })
        .await
    }

    pub(crate) async fn record_manual_name(
        &self,
        thread_id: String,
        now: i64,
    ) -> Result<(bool, Option<Marks>)> {
        self.transaction(now, move |document, created| {
            let previous = document
                .threads
                .get(&thread_id)
                .is_some_and(|marks| marks.manual_name);
            let mut transition = Transition::new(document)?;
            transition.update(&thread_id, |marks| marks.manual_name = true);
            let (delta, changed) = transition.finish();
            Ok(((previous, delta), changed || created))
        })
        .await
    }

    async fn transaction<T: Send + 'static>(
        &self,
        now: i64,
        operation: impl FnOnce(&mut Document, bool) -> Result<(T, bool)> + Send + 'static,
    ) -> Result<T> {
        let directory = self
            .directory
            .clone()
            .context("conversation marks storage is not configured")?;
        let permit = Arc::clone(&self.admission).acquire_owned().await?;
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            crate::storage::private_state::transaction(
                &directory.join(FILE_NAME),
                "conversation marks path has no parent",
                |path| {
                    Ok(match load(path)? {
                        Some(document) => (document, false),
                        None => (Document::created(now), true),
                    })
                },
                |(document, created)| operation(document, *created),
                |path, (document, _)| {
                    validate_capacity(document)?;
                    crate::storage::private_state::write_json(path, document)
                },
            )
        })
        .await
        .context("conversation marks worker failed")?
    }
}

fn read_json<T: DeserializeOwned>(path: &Path, name: &str) -> Result<Option<T>> {
    use crate::storage::private_state::ReadError;

    let bytes = crate::storage::private_state::read_bounded(path, MAXIMUM_STORE_BYTES).map_err(
        |error| match error {
            ReadError::Io(error) => anyhow::Error::from(error),
            ReadError::NotRegular => anyhow::anyhow!("{name} must be a regular file"),
            ReadError::TooLargeBeforeRead | ReadError::TooLargeAfterRead => {
                anyhow::anyhow!("{name} file exceeds its size limit")
            }
        },
    )?;
    let Some(bytes) = bytes else { return Ok(None) };
    serde_json::from_slice::<T>(&bytes)
        .map(Some)
        .with_context(|| format!("unreadable {name}; original preserved"))
}

fn load(path: &Path) -> Result<Option<Document>> {
    let Some(document) = read_json::<Document>(path, "conversation marks")? else {
        return Ok(None);
    };
    ensure!(
        document.schema_version == SCHEMA_VERSION,
        "unsupported conversation marks version"
    );
    document.validate()?;
    Ok(Some(document))
}

fn validate_capacity(value: &impl Serialize) -> Result<()> {
    ensure!(
        (serde_json::to_vec(value)?.len() as u64) < MAXIMUM_STORE_BYTES,
        "conversation marks capacity exceeded"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};
    use std::fs;

    fn store(directory: &tempfile::TempDir) -> ConversationMarksStore {
        ConversationMarksStore::new(Some(directory.path().to_path_buf()))
    }

    fn changes(wire: Value) -> Vec<Change> {
        serde_json::from_value(wire).unwrap()
    }

    async fn apply(store: &ConversationMarksStore, now: i64, wire: Value) -> Option<Marks> {
        store.update(changes(wire), now).await.unwrap()
    }

    #[tokio::test]
    async fn muting_survives_settlement_and_is_the_only_mark_a_thread_can_hold() {
        let directory = tempfile::tempdir().unwrap();
        let store = store(&directory);
        store.read(100).await.unwrap();
        let muted = apply(&store, 200, json!([{"op":"mute","threadId":"a"}]))
            .await
            .unwrap();
        assert!(muted.threads["a"].muted);
        assert!(store.is_muted("a".into(), 200).await.unwrap());
        assert!(!store.is_muted("b".into(), 200).await.unwrap());
        apply(
            &store,
            300,
            json!([{"op":"settle","threadId":"a","through":150}]),
        )
        .await;
        assert!(store.is_muted("a".into(), 300).await.unwrap());
        apply(&store, 400, json!([{"op":"unmute","threadId":"a"}])).await;
        assert!(!store.is_muted("a".into(), 400).await.unwrap());
        assert!(
            !ConversationMarksStore::new(None)
                .is_muted("a".into(), 400)
                .await
                .unwrap()
        );
    }

    #[tokio::test]
    async fn a_changes_view_syncs_per_thread_and_clearing_it_returns_to_branch() {
        let directory = tempfile::tempdir().unwrap();
        let store = store(&directory);
        store.read(100).await.unwrap();
        let since = ChangesView::Since {
            turn_id: "turn-7".into(),
            boundary: crate::changes::Boundary::End,
        };
        let delta = apply(&store, 200, json!([{"op":"setChangesView","threadId":"a","view":{"kind":"since","turnId":"turn-7","boundary":"end"}}])).await
            .unwrap();
        assert_eq!(
            serde_json::to_value(&delta.threads["a"]).unwrap(),
            json!({"revision": delta.revision,
                "changesView": {"kind": "since", "turnId": "turn-7", "boundary": "end"}})
        );
        assert_eq!(
            store.read(300).await.unwrap().threads["a"].changes_view,
            Some(since)
        );
        let cleared = apply(&store, 400, json!([{"op":"setChangesView","threadId":"a"}]))
            .await
            .unwrap();
        assert!(cleared.threads["a"].is_empty());
        assert!(!store.read(500).await.unwrap().threads.contains_key("a"));
    }

    #[tokio::test]
    async fn read_marks_only_advance_and_mark_all_read_drops_what_the_baseline_covers() {
        let directory = tempfile::tempdir().unwrap();
        let store = store(&directory);
        store.read(100).await.unwrap();
        let first = apply(
            &store,
            400,
            json!([{"op":"markRead","threadId":"a","through":300}]),
        )
        .await
        .unwrap();
        assert_eq!(first.threads["a"].seen_through, Some(300));
        assert!(
            apply(
                &store,
                400,
                json!([{"op":"markRead","threadId":"a","through":200}])
            )
            .await
            .is_none()
        );
        apply(
            &store,
            400,
            json!([{"op":"markUnread","threadId":"b"}, {"op":"pin","threadId":"a"}]),
        )
        .await;
        let delta = apply(&store, 500, json!([{"op":"markAllRead","through":900}]))
            .await
            .unwrap();
        assert_eq!(delta.read_baseline, 500);
        assert_eq!(delta.threads["a"].seen_through, None);
        assert!(delta.threads["a"].pinned);
        assert!(delta.threads["b"].is_empty());
        let marks = store.read(600).await.unwrap();
        assert_eq!(marks.threads.keys().collect::<Vec<_>>(), ["a"]);
        assert_eq!(marks.revision, delta.revision);
        assert!(
            apply(&store, 700, json!([{"op":"markAllRead","through":450}]))
                .await
                .is_none()
        );
    }

    #[tokio::test]
    async fn forgetting_a_thread_publishes_a_tombstone_at_a_new_revision() {
        let directory = tempfile::tempdir().unwrap();
        let store = store(&directory);
        let pinned = apply(&store, 10, json!([{"op":"pin","threadId":"a"}]))
            .await
            .unwrap();
        let delta = store.forget("a".into(), 20).await.unwrap().unwrap();
        assert!(delta.threads["a"].is_empty());
        assert!(delta.threads["a"].revision > pinned.threads["a"].revision);
        assert!(store.read(30).await.unwrap().threads.is_empty());
        assert!(store.forget("a".into(), 40).await.unwrap().is_none());
    }

    #[tokio::test]
    async fn settling_reads_through_and_unpins_and_only_unsettling_replaces_it() {
        let directory = tempfile::tempdir().unwrap();
        let store = store(&directory);
        store.read(100).await.unwrap();
        apply(&store, 400, json!([{"op":"pin","threadId":"a"}, {"op":"markRead","threadId":"a","through":300}, {"op":"markUnread","threadId":"a"}])).await;
        let settled = apply(
            &store,
            400,
            json!([{"op":"settle","threadId":"a","through":250}]),
        )
        .await
        .unwrap();
        assert_eq!(
            serde_json::to_value(&settled).unwrap(),
            json!({
                "schemaVersion": SCHEMA_VERSION,
                "revision": settled.revision,
                "readBaseline": 100,
                "threads": {"a": {
                    "revision": settled.revision,
                    "seenThrough": 300,
                    "settlement": {"state": "settled", "through": 250}
                }}
            })
        );
        let raised = apply(
            &store,
            600,
            json!([{"op":"settle","threadId":"a","through":500}]),
        )
        .await
        .unwrap();
        assert_eq!(raised.threads["a"].seen_through, Some(500));
        let unsettled = apply(
            &store,
            800,
            json!([{"op":"unsettle","threadId":"a","through":700}]),
        )
        .await
        .unwrap();
        assert_eq!(
            unsettled.threads["a"],
            ThreadMarks {
                revision: unsettled.revision,
                seen_through: Some(500),
                settlement: Some(Settlement {
                    state: SettlementState::Active,
                    through: 700
                }),
                ..ThreadMarks::default()
            }
        );
        let unread = apply(
            &store,
            800,
            json!([{"op":"markUnread","threadId":"a"}, {"op":"pin","threadId":"a"}]),
        )
        .await
        .unwrap();
        assert_eq!(
            unread.threads["a"].settlement,
            unsettled.threads["a"].settlement
        );
        let covered = apply(&store, 800, json!([{"op":"settle","threadId":"b","through":50}, {"op":"setPurpose","threadId":"b","purpose":"probe"}])).await
            .unwrap();
        assert_eq!(
            covered.threads["b"],
            ThreadMarks {
                revision: covered.revision,
                settlement: Some(Settlement {
                    state: SettlementState::Settled,
                    through: 50
                }),
                purpose: Some(Purpose::Probe),
                ..ThreadMarks::default()
            }
        );
    }

    #[tokio::test]
    async fn done_verdicts_write_only_changes_and_unsettle_suppresses_its_activity() {
        let directory = tempfile::tempdir().unwrap();
        let store = store(&directory);
        store.read(100).await.unwrap();
        let delta = store
            .record_done("a".into(), Some(300), 400)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(delta.schema_version, SCHEMA_VERSION);
        assert_eq!(delta.threads["a"].done_through, Some(300));
        assert!(
            store
                .record_done("a".into(), Some(300), 500)
                .await
                .unwrap()
                .is_none()
        );
        let cleared = store
            .record_done("a".into(), None, 500)
            .await
            .unwrap()
            .unwrap();
        assert!(cleared.threads["a"].is_empty());
        store
            .record_done("a".into(), Some(600), 700)
            .await
            .unwrap()
            .unwrap();
        let explicit = apply(
            &store,
            700,
            json!([{"op":"unsettle","threadId":"a","through":600}]),
        )
        .await
        .unwrap();
        assert_eq!(explicit.threads["a"].done_through, None);
        assert!(
            store
                .record_done("a".into(), Some(600), 800)
                .await
                .unwrap()
                .is_none()
        );
        assert_eq!(
            store.read(800).await.unwrap().threads["a"],
            explicit.threads["a"]
        );
        assert!(
            store
                .record_done("a".into(), Some(599), 800)
                .await
                .unwrap()
                .is_none()
        );
        let newer = store
            .record_done("a".into(), Some(601), 800)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(newer.threads["a"].done_through, Some(601));
        assert_eq!(
            newer.threads["a"].settlement,
            explicit.threads["a"].settlement
        );
        assert!(
            serde_json::from_value::<Change>(json!({"op":"done","threadId":"a","through":800}))
                .is_err()
        );
    }

    #[test]
    fn persisted_capacity_includes_the_json_writers_trailing_newline() {
        let numbers = vec![u128::MAX; 209_715];
        validate_capacity(&(&numbers, "x")).unwrap();
        assert!(validate_capacity(&(&numbers, "xx")).is_err());
    }

    #[tokio::test]
    async fn invalid_changes_are_refused_without_writing() {
        let directory = tempfile::tempdir().unwrap();
        let store = store(&directory);
        for wire in [
            json!([]),
            json!([{"op":"markUnread","threadId":" a"}]),
            json!([{"op":"setChangesView","threadId":"a","view":{"kind":"since","turnId":"","boundary":"end"}}]),
        ] {
            assert!(store.update(changes(wire), 10).await.is_err());
        }
        assert!(
            serde_json::from_value::<Change>(json!({"op":"setChangesView","threadId":"a",
                "view":{"kind":"lastTurn","turnId":"t"}}))
            .is_err()
        );
        assert!(!directory.path().join(FILE_NAME).exists());
    }

    #[tokio::test]
    async fn invalid_files_and_future_formats_are_never_replaced() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join(FILE_NAME);
        for bytes in [
            b"not json".as_slice(),
            br#"{"schemaVersion":99,"revision":0,"readBaseline":0,"threads":{}}"#,
        ] {
            fs::write(&path, bytes).unwrap();
            let store = store(&directory);
            assert!(
                store
                    .update(changes(json!([{"op":"markAllRead","through":10}])), 10)
                    .await
                    .is_err()
            );
            assert_eq!(fs::read(&path).unwrap(), bytes);
        }
    }
}
