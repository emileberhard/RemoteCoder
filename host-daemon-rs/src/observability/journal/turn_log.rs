use std::fs::OpenOptions;
use std::io::{BufWriter, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, UNIX_EPOCH};

use anyhow::Result;

use super::{CapOutcome, evict_oldest};
use crate::time::{civil_from_days, days_from_civil, unix_millis};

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
            sweep_expired_months(dir, day - RETENTION_DAYS)?;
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

fn sweep_expired_months(dir: &Path, cutoff_day: i64) -> Result<()> {
    let first_retained_month = civil_from_days(cutoff_day) / 100;
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        if file_month(&entry.file_name().to_string_lossy())
            .is_some_and(|month| month < first_retained_month)
            && entry.file_type()?.is_file()
        {
            std::fs::remove_file(entry.path())?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retention_keeps_the_whole_month_until_its_last_day_is_over_400_days_old() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path();
        let boundary = (days_from_civil(20251130).unwrap() + 400) * DAY_MS;
        let october = dir.join("turns-202510.jsonl");
        let november = dir.join("turns-202511.jsonl");
        let entries =
            b"{\"endedAt\":\"2025-11-01T00:00:00Z\"}\n{\"endedAt\":\"2025-11-30T00:00:00Z\"}\n";
        std::fs::write(&october, b"October records").unwrap();
        std::fs::write(&november, entries).unwrap();

        write_batch(dir, boundary, b"fixture\n", None, CAP_BYTES).unwrap();
        assert!(!october.exists());
        assert_eq!(std::fs::read(&november).unwrap(), entries);

        write_batch(dir, boundary + DAY_MS, b"fixture\n", None, CAP_BYTES).unwrap();
        assert!(!november.exists());
    }

    #[test]
    fn cap_evicts_the_oldest_closed_month_and_keeps_the_current_month() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path();
        let now = days_from_civil(20261205).unwrap() * DAY_MS;
        let previous = b"{\"endedAt\":\"2025-11-02T00:00:00Z\"}\n";
        std::fs::write(dir.join("turns-202511.jsonl"), previous).unwrap();
        std::fs::write(dir.join("turns-202512.jsonl"), previous).unwrap();

        let new = b"{\"endedAt\":\"2026-12-05T00:00:00Z\"}\n";
        let capacity = (previous.len() + new.len()) as u64;
        let (_, evicted) = write_batch(dir, now, new, Some(0), capacity).unwrap();
        assert_eq!(evicted.unwrap().files, 1);
        assert!(!dir.join("turns-202511.jsonl").exists());
        assert!(dir.join("turns-202512.jsonl").exists());
        let (_, unmet) = write_batch(dir, now, new, Some(0), (new.len() * 2 - 1) as u64).unwrap();
        assert!(!unmet.unwrap().is_met());
        assert_eq!(std::fs::read(dir.join("turns-202612.jsonl")).unwrap(), new);
    }
}
