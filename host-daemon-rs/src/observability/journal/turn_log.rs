use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, BufWriter, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, UNIX_EPOCH};

use anyhow::Result;
use serde_json::Value;

use super::{CapOutcome, evict_oldest};
use crate::storage::private_state;
use crate::time::{civil_from_days, days_from_civil, parse_rfc3339_millis, unix_millis};

const CAP_BYTES: u64 = 256 << 20;
const RETENTION_DAYS: i64 = 400;
const DAY_MS: i64 = 86_400_000;

pub(super) struct TurnLog {
    directory: PathBuf,
    day: Option<i64>,
    remaining: u64,
    over_cap_reported: bool,
}

impl TurnLog {
    pub(super) fn new(directory: PathBuf) -> Self {
        Self {
            directory,
            day: None,
            remaining: 0,
            over_cap_reported: false,
        }
    }

    pub(super) async fn write(&mut self, lines: Vec<u8>) -> Result<Option<CapOutcome>> {
        let now = unix_millis();
        let day = now.div_euclid(DAY_MS);
        let same_day = self.day == Some(day);
        if same_day && self.over_cap_reported && lines.len() as u64 > self.remaining {
            return Ok(None);
        }
        let directory = self.directory.clone();
        let remaining = self.remaining;
        let (remaining, report) = tokio::task::spawn_blocking(move || {
            write_batch(
                &directory,
                now,
                &lines,
                same_day.then_some(remaining),
                CAP_BYTES,
            )
        })
        .await??;
        self.remaining = remaining;
        self.day = Some(day);
        self.over_cap_reported = report.as_ref().is_some_and(|cap| !cap.is_met());
        Ok(report)
    }
}

fn write_batch(
    dir: &Path,
    now: i64,
    lines: &[u8],
    remaining: Option<u64>,
    cap: u64,
) -> Result<(u64, Option<CapOutcome>)> {
    let day = now.div_euclid(DAY_MS);
    let month = civil_from_days(day) / 100;
    let path = dir.join(format!("turns-{month:06}.jsonl"));
    let needed = lines.len() as u64;
    let mut report = None;
    let remaining = if let Some(remaining) = remaining.filter(|headroom| *headroom >= needed) {
        remaining
    } else {
        std::fs::create_dir_all(dir)?;
        if remaining.is_none() {
            trim_expired(dir, now - RETENTION_DAYS * DAY_MS)?;
        }
        let mut closed = Vec::new();
        let mut current = 0;
        let mut unreadable = 0;
        for result in std::fs::read_dir(dir)? {
            let Ok(entry) = result else {
                unreadable += 1;
                continue;
            };
            let Some(file_month) = file_month(&entry.file_name().to_string_lossy()) else {
                continue;
            };
            let Ok(metadata) = entry.path().symlink_metadata() else {
                unreadable += 1;
                continue;
            };
            if !metadata.is_file() {
                unreadable += 1;
                continue;
            }
            if file_month == month {
                current = metadata.len();
            } else if let Some(first) = days_from_civil(file_month * 100 + 1) {
                closed.push((
                    UNIX_EPOCH + Duration::from_secs(first.max(0) as u64 * 86_400),
                    metadata.len(),
                    entry.path(),
                ));
            }
        }
        let outcome = evict_oldest(closed, current.saturating_add(needed), unreadable, cap);
        let remaining = outcome.retained_bytes.map_or(0, |size| {
            cap.saturating_sub(size) + if outcome.is_met() { needed } else { 0 }
        });
        if outcome.files > 0 || !outcome.is_met() {
            report = Some(outcome);
        }
        remaining
    };
    if needed > remaining {
        return Ok((remaining, report));
    }
    let file = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    let mut file = BufWriter::new(file);
    file.write_all(lines)?;
    file.flush()?;
    Ok((remaining - needed, report))
}

fn file_month(name: &str) -> Option<u32> {
    let text = name.strip_prefix("turns-")?.strip_suffix(".jsonl")?;
    if text.len() != 6 || !text.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let month = text.parse::<u32>().ok()?;
    days_from_civil(month * 100 + 1)?;
    Some(month)
}

fn trim_expired(dir: &Path, cutoff: i64) -> Result<()> {
    let cutoff_month = civil_from_days(cutoff.div_euclid(DAY_MS)) / 100;
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let Some(month) = file_month(&entry.file_name().to_string_lossy()) else {
            continue;
        };
        let path = entry.path();
        if month > cutoff_month || !entry.file_type()?.is_file() {
            continue;
        }
        if month < cutoff_month {
            std::fs::remove_file(path)?;
            continue;
        }
        let mut source = BufReader::new(File::open(&path)?);
        let mut line = Vec::new();
        let mut expired = false;
        while source.read_until(b'\n', &mut line)? > 0 {
            let at = serde_json::from_slice::<Value>(&line)
                .ok()
                .and_then(|row| row["endedAt"].as_str().and_then(parse_rfc3339_millis));
            if at.is_some_and(|stamp| stamp >= cutoff) {
                break;
            }
            expired = true;
            line.clear();
        }
        if expired {
            private_state::replace_with(&path, |target| {
                target.write_all(&line)?;
                std::io::copy(&mut source, target)?;
                Ok(())
            })?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retention_trims_the_cutoff_month_and_cap_evicts_the_oldest_closed_month() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path();
        let now = parse_rfc3339_millis("2026-12-05T00:00:00Z").unwrap();
        let before = b"{\"endedAt\":\"2025-11-01T00:00:00Z\"}\n";
        let after = b"{\"endedAt\":\"2025-11-02T00:00:00Z\"}\n";
        std::fs::write(dir.join("turns-202510.jsonl"), before).unwrap();
        std::fs::write(
            dir.join("turns-202511.jsonl"),
            [before.as_slice(), after.as_slice()].concat(),
        )
        .unwrap();
        std::fs::write(dir.join("turns-202512.jsonl"), after).unwrap();
        let cutoff = parse_rfc3339_millis("2025-11-02T00:00:00Z").unwrap();
        trim_expired(dir, cutoff).unwrap();
        assert!(!dir.join("turns-202510.jsonl").exists());
        assert_eq!(
            std::fs::read(dir.join("turns-202511.jsonl")).unwrap(),
            after
        );

        let new = b"{\"endedAt\":\"2026-12-05T00:00:00Z\"}\n";
        let capacity = (after.len() + new.len()) as u64;
        let (_, evicted) = write_batch(dir, now, new, Some(0), capacity).unwrap();
        assert_eq!(evicted.unwrap().files, 1);
        assert!(!dir.join("turns-202511.jsonl").exists());
        assert!(dir.join("turns-202512.jsonl").exists());
        let (_, unmet) = write_batch(dir, now, new, Some(0), (new.len() * 2 - 1) as u64).unwrap();
        assert!(!unmet.unwrap().is_met());
        assert_eq!(std::fs::read(dir.join("turns-202612.jsonl")).unwrap(), new);
    }
}
