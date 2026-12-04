use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;
use std::time::{Duration, Instant};

use regex::Regex;
use rusqlite::{Connection, OpenFlags, OptionalExtension};

const ERROR_STEP: i64 = 17;
const MAX_PAYLOAD_BYTES: i64 = 16_384;
const READ_TIMEOUT: Duration = Duration::from_millis(250);
static API_ERROR: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?s)Error \d{3}, Message: (.*?), Status: [A-Z_0-9]+|[A-Z_]+ \(code \d{3}\): ([^\p{Cc}]+)",
    )
    .expect("Antigravity error syntax")
});
static QUOTA_EXHAUSTED: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"\breason"?\s*:\s*"?QUOTA_EXHAUSTED\b|\bQUOTA_EXHAUSTED \(code 429\)"#)
        .expect("Antigravity quota reason syntax")
});
static RESET_TIME: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"\bquotaResetTimeStamp"?\s*:\s*"?([^\s"\],}]+)"#)
        .expect("Antigravity reset time syntax")
});
static RESET_DELAY: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"\b(?:quotaResetDelay"?\s*:\s*"?|Resets in )((?:\d+(?:\.\d+)?(?:ns|us|µs|μs|ms|h|m|s))+)"#)
        .expect("Antigravity reset delay syntax")
});

static DURATION_PART: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(\d+(?:\.\d+)?)(ns|us|µs|μs|ms|h|m|s)").expect("Go duration syntax")
});

#[derive(Clone, Copy, PartialEq, Eq)]
struct Identity(u64, u64);

pub(super) struct SessionBaseline {
    path: PathBuf,
    identity: Option<Identity>,
    last_step: Option<i64>,
}

pub(super) struct NativeFailure {
    pub(super) message: String,
    pub(super) quota_exhausted: bool,
}

impl SessionBaseline {
    pub(super) async fn capture(profile: &Path, session: &str) -> Option<Self> {
        if session.is_empty()
            || session.len() > 128
            || !session
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
        {
            return None;
        }
        let path = profile
            .join("antigravity-cli/conversations")
            .join(format!("{session}.db"));
        tokio::task::spawn_blocking(move || {
            let identity = identity(&path).ok()?;
            let last_step = if let Some(identity) = identity {
                let db = open(&path).ok()?;
                let has_steps = db
                    .query_row(
                        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'steps'",
                        [],
                        |_| Ok(()),
                    )
                    .optional()
                    .ok()?
                    .is_some();
                let last_step = if has_steps {
                    db.query_row("SELECT max(idx) FROM steps", [], |row| {
                        row.get::<_, Option<i64>>(0)
                    })
                    .ok()?
                } else {
                    None
                };
                if self::identity(&path).ok()? != Some(identity) {
                    return None;
                }
                last_step
            } else {
                None
            };
            Some(Self {
                path,
                identity,
                last_step,
            })
        })
        .await
        .ok()
        .flatten()
    }

    pub(super) async fn failure(self) -> Option<NativeFailure> {
        tokio::task::spawn_blocking(move || {
            let found = identity(&self.path).ok()??;
            if self.identity.is_some_and(|identity| identity != found) {
                return None;
            }
            let db = open(&self.path).ok()?;
            let (step_type, payload): (i64, Option<Vec<u8>>) = db
                .query_row(
                    "SELECT step_type, CASE WHEN step_type = ?1 THEN substr(CAST(step_payload AS BLOB), 1, ?2) END
                     FROM steps WHERE (?3 IS NULL OR idx > ?3) ORDER BY idx DESC LIMIT 1",
                    rusqlite::params![ERROR_STEP, MAX_PAYLOAD_BYTES, self.last_step],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .optional()
                .ok()??;
            if step_type != ERROR_STEP || identity(&self.path).ok()? != Some(found) {
                return None;
            }
            let text = String::from_utf8_lossy(payload.as_deref().unwrap_or_default());
            Some(parse_failure(&text))
        })
        .await
        .ok()
        .flatten()
    }
}

fn identity(path: &Path) -> std::io::Result<Option<Identity>> {
    match path.symlink_metadata() {
        Ok(metadata) if metadata.is_file() && metadata.nlink() == 1 => {
            Ok(Some(Identity(metadata.dev(), metadata.ino())))
        }
        Ok(_) => Err(std::io::Error::other("unexpected Antigravity session file")),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn open(path: &Path) -> rusqlite::Result<Connection> {
    let mut db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    db.busy_timeout(Duration::from_millis(100))?;
    db.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA mmap_size=0;")?;
    db.set_limit(rusqlite::limits::Limit::SQLITE_LIMIT_LENGTH, 16 << 20)?;
    let started = Instant::now();
    db.progress_handler(1000, Some(move || started.elapsed() >= READ_TIMEOUT))?;
    Ok(db)
}

fn parse_failure(text: &str) -> NativeFailure {
    let quota_exhausted = QUOTA_EXHAUSTED.is_match(text);
    let mut message = API_ERROR
        .captures(text)
        .and_then(|parts| parts.get(1).or_else(|| parts.get(2)))
        .map_or_else(
            || {
                if quota_exhausted {
                    "Gemini’s Antigravity quota is exhausted"
                } else {
                    "Antigravity recorded an error during this turn"
                }
            },
            |part| part.as_str().trim(),
        )
        .to_owned();
    if quota_exhausted && let Some(reset) = reset_at(text, time::OffsetDateTime::now_utc()) {
        message.push_str(&format!(" (resets at {reset})"));
    }
    NativeFailure {
        message,
        quota_exhausted,
    }
}

fn reset_at(text: &str, now: time::OffsetDateTime) -> Option<String> {
    use time::format_description::well_known::Rfc3339;
    if let Some(reset) = RESET_TIME.captures(text).and_then(|parts| parts.get(1)) {
        let reset = reset.as_str();
        if time::OffsetDateTime::parse(reset, &Rfc3339).is_ok() {
            return Some(reset.to_owned());
        }
    }
    let delay = RESET_DELAY.captures(text)?.get(1)?.as_str();
    let seconds = DURATION_PART
        .captures_iter(delay)
        .try_fold(0.0, |sum, parts| {
            let amount = parts.get(1)?.as_str().parse::<f64>().ok()?;
            let scale = match parts.get(2)?.as_str() {
                "ns" => 1e-9,
                "us" | "µs" | "μs" => 1e-6,
                "ms" => 1e-3,
                "s" => 1.0,
                "m" => 60.0,
                "h" => 3600.0,
                _ => return None,
            };
            Some(sum + amount * scale)
        })?;
    let duration = time::Duration::checked_seconds_f64(seconds)?;
    (seconds > 0.0).then_some(())?;
    now.checked_add(duration)?.format(&Rfc3339).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_quota_reset_delay_is_anchored_to_the_observation() {
        let now = time::OffsetDateTime::UNIX_EPOCH;
        assert_eq!(
            reset_at("QUOTA_EXHAUSTED (code 429): Resets in 1h2m3s.", now).as_deref(),
            Some("1970-01-01T01:02:03Z"),
        );
    }

    #[tokio::test]
    async fn only_a_new_last_error_in_the_same_native_session_counts() {
        let home = tempfile::tempdir().unwrap();
        let directory = home.path().canonicalize().unwrap();
        let conversations = directory.join("antigravity-cli/conversations");
        std::fs::create_dir_all(&conversations).unwrap();
        let path = conversations.join("fixture.db");
        let write = Connection::open(&path).unwrap();
        write.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)", []).unwrap();
        let error = b"QUOTA_EXHAUSTED (code 429): Gemini credits are exhausted\nreason:QUOTA_EXHAUSTED quotaResetTimeStamp:2099-12-01T04:05:06Z";
        write
            .execute("INSERT INTO steps VALUES (1, 17, ?)", [&error[..]])
            .unwrap();
        let stale = SessionBaseline::capture(&directory, "fixture")
            .await
            .unwrap();
        assert!(stale.failure().await.is_none());
        let next = SessionBaseline::capture(&directory, "fixture")
            .await
            .unwrap();
        write
            .execute("INSERT INTO steps VALUES (2, 17, ?)", [&error[..]])
            .unwrap();
        let failure = next.failure().await.unwrap();
        assert!(failure.quota_exhausted);
        assert_eq!(
            failure.message,
            "Gemini credits are exhausted (resets at 2099-12-01T04:05:06Z)"
        );
        let recovered = SessionBaseline::capture(&directory, "fixture")
            .await
            .unwrap();
        write
            .execute(
                "INSERT INTO steps VALUES (3, 17, ?), (4, 15, NULL)",
                [&error[..]],
            )
            .unwrap();
        assert!(recovered.failure().await.is_none());
        assert!(
            SessionBaseline::capture(&directory, "../fixture")
                .await
                .is_none()
        );
    }
}
