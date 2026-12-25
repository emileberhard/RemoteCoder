use super::{
    CacheAdmission, FileRevision, HistoryIndex, MAX_HEADER_CACHE_BYTES, MAX_HEADER_CACHE_ENTRIES,
};
use crate::storage::{file_revision::SampledRevision, private_state};
use anyhow::{Result, ensure};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const FORMAT: u32 = 1;
type Entry = (PathBuf, FileRevision, Option<Value>);

fn load(path: &Path) -> Result<Vec<Entry>> {
    let Some(bytes) = private_state::read_bounded(path, MAX_HEADER_CACHE_BYTES as u64)
        .map_err(|error| anyhow::anyhow!("reading header snapshot: {error:?}"))?
    else {
        return Ok(Vec::new());
    };
    let (digest, body) = bytes
        .split_at_checked(blake3::OUT_LEN)
        .ok_or_else(|| anyhow::anyhow!("truncated header snapshot"))?;
    ensure!(
        blake3::hash(body).as_bytes() == digest,
        "damaged header snapshot"
    );
    let (format, entries): (u32, Vec<Entry>) = serde_json::from_slice(body)?;
    ensure!(
        format == FORMAT && entries.len() <= MAX_HEADER_CACHE_ENTRIES,
        "incompatible header snapshot"
    );
    Ok(entries)
}

impl HistoryIndex {
    pub(super) fn restore_once(&mut self, path: &Path) {
        if self.last_snapshot.is_some() {
            return;
        }
        match load(path) {
            Ok(entries) => {
                for (path, revision, header) in entries {
                    if !self.entries.contains_key(&path) {
                        self.cache_header(
                            &path,
                            SampledRevision::settled(revision),
                            header.map(std::sync::Arc::new),
                            CacheAdmission::Scan,
                        );
                    }
                }
            }
            Err(error) => tracing::warn!(%error, "rebuilding Claude header snapshot"),
        }
    }

    pub(super) fn save_if_changed(&mut self, path: &Path) {
        if let Some((saved, scans, count)) = self.last_snapshot
            && (saved.elapsed() < Duration::from_secs(300)
                || (scans == self.header_scans && count == self.entries.len()))
        {
            return;
        }
        self.last_snapshot = Some((Instant::now(), self.header_scans, self.entries.len()));
        if let Err(error) = self.save(path) {
            tracing::warn!(%error, "could not save Claude header snapshot");
        }
    }

    fn save(&self, path: &Path) -> Result<()> {
        let entries: Vec<_> = self
            .entries
            .iter()
            .filter(|(path, entry)| path.to_str().is_some() && entry.source.is_settled())
            .map(|(path, entry)| (path, entry.source.revision(), entry.header.as_deref()))
            .collect();
        let mut bytes = vec![0; blake3::OUT_LEN];
        serde_json::to_writer(&mut bytes, &(FORMAT, entries))?;
        ensure!(
            bytes.len() <= MAX_HEADER_CACHE_BYTES,
            "header snapshot exceeds size limit"
        );
        let (digest, body) = bytes.split_at_mut(blake3::OUT_LEN);
        digest.copy_from_slice(blake3::hash(body).as_bytes());
        private_state::remove_dead_writer_temporaries(path)?;
        private_state::replace(path, &bytes)
    }
}
