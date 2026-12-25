use std::fs;
use std::os::unix::fs::MetadataExt;
use std::time::{Duration, SystemTime};
use tokio::time::Instant;

const SAME_TIMESTAMP_WINDOW: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct FileRevision {
    device: u64,
    inode: u64,
    pub length: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

impl From<fs::Metadata> for FileRevision {
    fn from(metadata: fs::Metadata) -> Self {
        Self {
            device: metadata.dev(),
            inode: metadata.ino(),
            length: metadata.len(),
            modified: (metadata.mtime(), metadata.mtime_nsec()),
            changed: (metadata.ctime(), metadata.ctime_nsec()),
        }
    }
}

impl FileRevision {
    fn identifies_content_read_after(&self, sampled: SystemTime) -> bool {
        if !cfg!(target_os = "linux") {
            return true;
        }
        let (Ok(seconds), Ok(nanoseconds)) =
            (u64::try_from(self.changed.0), u32::try_from(self.changed.1))
        else {
            return false;
        };
        sampled
            .duration_since(SystemTime::UNIX_EPOCH + Duration::new(seconds, nanoseconds))
            .is_ok_and(|unchanged_for| unchanged_for >= SAME_TIMESTAMP_WINDOW)
    }
}

#[derive(Debug, Clone)]
pub(crate) struct SampledRevision {
    revision: FileRevision,
    sampled: Instant,
    settled: bool,
}

impl SampledRevision {
    pub(crate) fn before_reading(metadata: fs::Metadata) -> Self {
        Self::at(metadata, SystemTime::now())
    }

    fn at(metadata: fs::Metadata, now: SystemTime) -> Self {
        let revision = FileRevision::from(metadata);
        Self {
            settled: revision.identifies_content_read_after(now),
            sampled: Instant::now(),
            revision,
        }
    }

    pub(crate) fn settled(revision: FileRevision) -> Self {
        Self {
            revision,
            sampled: Instant::now(),
            settled: true,
        }
    }

    pub(crate) fn revision(&self) -> &FileRevision {
        &self.revision
    }

    pub(crate) fn is_settled(&self) -> bool {
        self.settled
    }

    pub(crate) fn still_describes(&self, current: &FileRevision) -> bool {
        self.revision == *current
            && (self.settled || self.sampled.elapsed() < SAME_TIMESTAMP_WINDOW)
    }
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn only_a_file_at_rest_when_sampled_is_reused_later() {
        let file = tempfile::NamedTempFile::new().unwrap();
        let metadata = || file.path().metadata().unwrap();
        let just_written = SampledRevision::at(metadata(), SystemTime::now());
        let at_rest = SampledRevision::at(metadata(), SystemTime::now() + SAME_TIMESTAMP_WINDOW);
        let current = FileRevision::from(metadata());
        assert!(just_written.still_describes(&current));
        tokio::time::advance(SAME_TIMESTAMP_WINDOW).await;
        assert!(!just_written.still_describes(&current));
        assert!(at_rest.still_describes(&current));
        std::fs::write(file.path(), "appended").unwrap();
        assert!(!at_rest.still_describes(&FileRevision::from(metadata())));
    }
}
