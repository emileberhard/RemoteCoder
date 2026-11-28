use std::fs;
use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use super::{private_state, visuals::valid_title};
use crate::ids::sha256_hex;

pub(crate) const MAX_VALUE_BYTES: usize = 256 * 1024;
pub(crate) const MAX_VISUALS_PER_THREAD: usize = 64;
pub(crate) const MAX_TOTAL_BYTES: u64 = 256 * 1024 * 1024;
const MAX_RECORD_BYTES: u64 = MAX_VALUE_BYTES as u64 + 4096;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct VisualState {
    pub title: String,
    pub revision: u64,
    pub json: Option<String>,
    pub path: PathBuf,
}

pub(crate) struct Publication {
    pub count: u32,
    pub other_titles: Vec<String>,
}

#[derive(Debug)]
pub(crate) enum VisualStateError {
    InvalidTitle,
    InvalidJson,
    TooLarge { bytes: usize, limit: usize },
    ThreadFull { limit: usize },
    HostFull { limit: u64 },
    Unavailable(io::Error),
}

impl std::error::Error for VisualStateError {}

impl From<io::Error> for VisualStateError {
    fn from(error: io::Error) -> Self {
        Self::Unavailable(error)
    }
}

impl std::fmt::Display for VisualStateError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidTitle => f.write_str("title is empty, too long or has control characters"),
            Self::InvalidJson => f.write_str("state is not valid JSON"),
            Self::TooLarge { bytes, limit } => {
                write!(f, "state is {bytes} bytes; the limit is {limit}")
            }
            Self::ThreadFull { limit } => write!(
                f,
                "this conversation already has {limit} visuals with records"
            ),
            Self::HostFull { limit } => write!(
                f,
                "saved visual state on this host has reached {limit} bytes"
            ),
            Self::Unavailable(error) => error.fmt(f),
        }
    }
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Record {
    schema_version: u32,
    title: String,
    publications: u32,
    revision: u64,
    updated_at: String,
    value: Box<RawValue>,
}

impl Record {
    fn new(title: String) -> Self {
        Self {
            schema_version: 1,
            title,
            publications: 0,
            revision: 0,
            updated_at: String::new(),
            value: serde_json::value::to_raw_value(&()).expect("null is JSON"),
        }
    }
}

#[derive(Clone)]
pub(crate) struct VisualStateStore {
    root: PathBuf,
    total: Arc<Mutex<u64>>,
}

fn files(directory: &Path) -> io::Result<Vec<fs::DirEntry>> {
    let entries = match fs::read_dir(directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    entries
        .filter_map(|entry| match entry {
            Ok(entry) if entry.path().extension().is_some_and(|ext| ext == "json") => {
                match entry.file_type() {
                    Ok(kind) if kind.is_file() => Some(Ok(entry)),
                    Ok(_) => None,
                    Err(error) => Some(Err(error)),
                }
            }
            Ok(_) => None,
            Err(error) => Some(Err(error)),
        })
        .collect()
}

fn read_record(path: &Path) -> io::Result<Option<(Record, u64)>> {
    let bytes =
        private_state::read_bounded(path, MAX_RECORD_BYTES).map_err(|error| match error {
            private_state::ReadError::Io(error) => error,
            other => io::Error::other(format!("invalid visual state file: {other:?}")),
        })?;
    bytes
        .map(|bytes| {
            let record: Record = serde_json::from_slice(&bytes)?;
            if record.schema_version != 1 {
                return Err(io::Error::other("unsupported visual state schema"));
            }
            Ok((record, bytes.len() as u64))
        })
        .transpose()
}

impl VisualStateStore {
    pub(crate) fn open(root: PathBuf) -> io::Result<Self> {
        private_state::ensure_private_directory(&root).map_err(io::Error::other)?;
        let mut total = 0;
        for entry in fs::read_dir(&root)? {
            let entry = entry?;
            if entry.file_type()?.is_dir() && entry.file_name().len() == 64 {
                total += files(&entry.path())?.into_iter().try_fold(0, |sum, file| {
                    Ok::<_, io::Error>(sum + file.metadata()?.len())
                })?;
            }
        }
        Ok(Self {
            root,
            total: Arc::new(Mutex::new(total)),
        })
    }

    fn directory(&self, thread: &str) -> PathBuf {
        self.root.join(sha256_hex(thread))
    }

    pub(crate) fn path(&self, thread: &str, title: &str) -> PathBuf {
        self.directory(thread)
            .join(format!("{}.json", &sha256_hex(title)[..32]))
    }

    async fn work<T: Send + 'static>(
        &self,
        operation: impl FnOnce(Self, &mut u64) -> Result<T, VisualStateError> + Send + 'static,
    ) -> Result<T, VisualStateError> {
        let store = self.clone();
        tokio::task::spawn_blocking(move || {
            let total = Arc::clone(&store.total);
            let mut total = total
                .lock()
                .map_err(|_| io::Error::other("visual state owner failed"))?;
            operation(store, &mut total)
        })
        .await
        .map_err(io::Error::other)?
    }

    pub(crate) async fn read(
        &self,
        thread: &str,
        title: &str,
    ) -> Result<VisualState, VisualStateError> {
        if !valid_title(title) {
            return Err(VisualStateError::InvalidTitle);
        }
        let path = self.path(thread, title);
        let title = title.to_owned();
        self.work(move |_, _| {
            let record = read_record(&path)?.map(|(record, _)| record);
            if record.as_ref().is_some_and(|record| record.title != title) {
                return Err(io::Error::other("visual state title does not match its path").into());
            }
            Ok(Self::state(
                path,
                record.unwrap_or_else(|| Record::new(title)),
            ))
        })
        .await
    }

    fn state(path: PathBuf, record: Record) -> VisualState {
        VisualState {
            title: record.title,
            revision: record.revision,
            json: (record.revision != 0).then(|| record.value.get().to_owned()),
            path,
        }
    }

    pub(crate) async fn write(
        &self,
        thread: &str,
        title: &str,
        json: &str,
    ) -> Result<VisualState, VisualStateError> {
        if json.len() > MAX_VALUE_BYTES {
            return Err(VisualStateError::TooLarge {
                bytes: json.len(),
                limit: MAX_VALUE_BYTES,
            });
        }
        let json = json.to_owned();
        self.update(
            thread,
            title,
            private_state::write_json,
            move |record, _, _| {
                record.value =
                    RawValue::from_string(json).map_err(|_| VisualStateError::InvalidJson)?;
                record.revision = record
                    .revision
                    .checked_add(1)
                    .ok_or_else(|| io::Error::other("visual state revision exhausted"))?;
                Ok(())
            },
        )
        .await
        .map(|(state, ())| state)
    }

    pub(crate) async fn record_publication(
        &self,
        thread: &str,
        title: &str,
    ) -> Result<Publication, VisualStateError> {
        self.update(
            thread,
            title,
            private_state::write_json,
            |record, path, files| {
                let mut other = Vec::new();
                for file in files {
                    if file.path() != path
                        && let Ok(Some((candidate, _))) = read_record(&file.path())
                        && candidate.publications > 0
                    {
                        other.push((candidate.updated_at, candidate.title));
                    }
                }
                other.sort_unstable_by(|left, right| right.cmp(left));
                record.publications = record.publications.saturating_add(1);
                Ok(Publication {
                    count: record.publications,
                    other_titles: other.into_iter().take(8).map(|(_, title)| title).collect(),
                })
            },
        )
        .await
        .map(|(_, publication)| publication)
    }

    async fn update<T: Send + 'static>(
        &self,
        thread: &str,
        title: &str,
        commit: impl FnOnce(&Path, &Record) -> anyhow::Result<()> + Send + 'static,
        mutate: impl FnOnce(&mut Record, &Path, Vec<fs::DirEntry>) -> Result<T, VisualStateError>
        + Send
        + 'static,
    ) -> Result<(VisualState, T), VisualStateError> {
        if !valid_title(title) {
            return Err(VisualStateError::InvalidTitle);
        }
        let path = self.path(thread, title);
        let directory = self.directory(thread);
        let title = title.to_owned();
        self.work(move |_, total| {
            let files = files(&directory)?;
            let exists = path.try_exists()?;
            if !exists && files.len() >= MAX_VISUALS_PER_THREAD {
                return Err(VisualStateError::ThreadFull {
                    limit: MAX_VISUALS_PER_THREAD,
                });
            }
            let accounted = *total;
            let updated = private_state::transaction(
                &path,
                "visual state has no directory",
                |path| Ok(read_record(path)?.unwrap_or_else(|| (Record::new(title.clone()), 0))),
                |(record, old_size)| {
                    if record.title != title {
                        return Err(
                            io::Error::other("visual state title does not match its path").into(),
                        );
                    }
                    let result = mutate(record, &path, files)?;
                    record.updated_at = crate::time::rfc3339_millis(crate::time::unix_seconds());
                    let new_size = serde_json::to_vec(record)?.len() as u64 + 1;
                    if new_size > *old_size
                        && accounted.saturating_sub(*old_size) + new_size > MAX_TOTAL_BYTES
                    {
                        return Err(VisualStateError::HostFull {
                            limit: MAX_TOTAL_BYTES,
                        }
                        .into());
                    }
                    Ok(((result, *old_size, new_size), true))
                },
                |path, (record, old_size)| {
                    let result = commit(path, record);
                    if result.is_err()
                        && let Ok(metadata) = fs::metadata(path)
                    {
                        *total = total.saturating_sub(*old_size) + metadata.len();
                    }
                    result
                },
            );
            if updated.is_err() && !exists && matches!(path.try_exists(), Ok(false)) {
                let _ = fs::remove_file(path.with_extension("lock"));
                let _ = fs::remove_dir(&directory);
            }
            let (result, old_size, new_size) = updated.map_err(|error| {
                error
                    .downcast::<VisualStateError>()
                    .unwrap_or_else(|error| io::Error::other(error).into())
            })?;
            *total = total.saturating_sub(old_size) + new_size;
            let record = read_record(&path)?
                .ok_or_else(|| io::Error::other("visual state write disappeared"))?
                .0;
            Ok((Self::state(path, record), result))
        })
        .await
    }

    pub(crate) async fn copy_thread(&self, from: &str, to: &str) -> Result<(), VisualStateError> {
        let source = self.directory(from);
        let target = self.directory(to);
        self.work(move |store, total| {
            let files = files(&source)?;
            if files.is_empty() {
                return Ok(());
            }
            let size = files.iter().try_fold(0, |sum, file| {
                Ok::<_, io::Error>(sum + file.metadata()?.len())
            })?;
            if *total + size > MAX_TOTAL_BYTES {
                return Err(VisualStateError::HostFull {
                    limit: MAX_TOTAL_BYTES,
                });
            }
            if target.try_exists()? {
                return Err(io::Error::new(
                    ErrorKind::AlreadyExists,
                    "fork visual state already exists",
                )
                .into());
            }
            let staged = tempfile::tempdir_in(&store.root)?;
            for file in files {
                let bytes = private_state::read_bounded(&file.path(), MAX_RECORD_BYTES)
                    .map_err(|error| io::Error::other(format!("{error:?}")))?
                    .ok_or_else(|| io::Error::other("source visual state disappeared"))?;
                private_state::replace(&staged.path().join(file.file_name()), &bytes)
                    .map_err(io::Error::other)?;
            }
            fs::rename(staged.path(), &target)?;
            *total += size;
            fs::File::open(&store.root)?.sync_all()?;
            Ok(())
        })
        .await
    }

    pub(crate) async fn forget_thread(&self, thread: &str) -> Result<(), VisualStateError> {
        let directory = self.directory(thread);
        self.work(move |store, total| {
            if !directory.try_exists()? {
                return Ok(());
            }
            let size = files(&directory)?.iter().try_fold(0, |sum, file| {
                Ok::<_, io::Error>(sum + file.metadata()?.len())
            })?;
            let retired = tempfile::tempdir_in(&store.root)?;
            fs::rename(directory, retired.path().join("forgotten"))?;
            *total = total.saturating_sub(size);
            fs::File::open(&store.root)?.sync_all()?;
            retired.close()?;
            Ok(())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn preserves_revisions_and_copies_state_independently() {
        let directory = tempfile::tempdir().unwrap();
        let store = VisualStateStore::open(directory.path().join("visual-state")).unwrap();
        let absent = store.read("source", "Plan").await.unwrap();
        assert_eq!((absent.revision, absent.json), (0, None));
        assert!(matches!(
            store.write("source", "Plan", "{[}").await,
            Err(VisualStateError::InvalidJson)
        ));
        assert_eq!(
            store
                .write("source", "Plan", "null")
                .await
                .unwrap()
                .json
                .as_deref(),
            Some("null")
        );
        assert_eq!(
            store
                .record_publication("source", "Plan")
                .await
                .unwrap()
                .count,
            1
        );
        assert_eq!(
            store
                .record_publication("source", "Plan")
                .await
                .unwrap()
                .count,
            2
        );
        let updated = store
            .write("source", "Plan", r#"{"ticked":[1]}"#)
            .await
            .unwrap();
        assert_eq!(updated.revision, 2);
        store.copy_thread("source", "fork").await.unwrap();
        let copied = store.read("fork", "Plan").await.unwrap();
        assert_eq!((copied.revision, &copied.json), (2, &updated.json));
        assert_ne!(copied.path, updated.path);
        store
            .write("fork", "Plan", r#"{"ticked":[2]}"#)
            .await
            .unwrap();
        store.forget_thread("source").await.unwrap();
        assert!(!store.directory("source").exists());
        assert_eq!(
            store.read("fork", "Plan").await.unwrap().json.as_deref(),
            Some(r#"{"ticked":[2]}"#)
        );
    }

    #[tokio::test]
    async fn reconciles_quota_when_directory_sync_fails_after_rename() {
        let directory = tempfile::tempdir().unwrap();
        let store = VisualStateStore::open(directory.path().join("visual-state")).unwrap();
        let error = store
            .update(
                "source",
                "Plan",
                |path, record| {
                    private_state::write_json_with_sync(path, record, |_| {
                        Err(io::Error::other("test sync failed"))
                    })
                },
                |record, _, _| {
                    record.revision = 1;
                    record.value = RawValue::from_string("true".into()).unwrap();
                    Ok(())
                },
            )
            .await;
        assert!(matches!(error, Err(VisualStateError::Unavailable(_))));
        let state = store.read("source", "Plan").await.unwrap();
        assert_eq!(state.json.as_deref(), Some("true"));
        assert_eq!(
            *store.total.lock().unwrap(),
            fs::metadata(state.path).unwrap().len()
        );
        assert_eq!(
            store
                .write("source", "Plan", "false")
                .await
                .unwrap()
                .revision,
            2
        );
    }

    #[tokio::test]
    async fn refuses_growth_at_each_limit_without_losing_accepted_state() {
        let directory = tempfile::tempdir().unwrap();
        let store = VisualStateStore::open(directory.path().join("visual-state")).unwrap();
        let too_large = format!("\"{}\"", "x".repeat(MAX_VALUE_BYTES - 1));
        assert!(matches!(
            store.write("source", "Plan", &too_large).await,
            Err(VisualStateError::TooLarge { .. })
        ));
        for index in 0..MAX_VISUALS_PER_THREAD {
            store
                .write("source", &index.to_string(), "true")
                .await
                .unwrap();
        }
        assert!(matches!(
            store.record_publication("source", "Plan").await,
            Err(VisualStateError::ThreadFull { .. })
        ));
        assert!(!store.path("source", "Plan").with_extension("lock").exists());
        *store.total.lock().unwrap() = MAX_TOTAL_BYTES;
        assert!(matches!(
            store.write("source", "0", "\"larger\"").await,
            Err(VisualStateError::HostFull { .. })
        ));
        assert_eq!(
            store.read("source", "0").await.unwrap().json.as_deref(),
            Some("true")
        );
        assert_eq!(store.write("source", "0", "0").await.unwrap().revision, 2);
    }
}
