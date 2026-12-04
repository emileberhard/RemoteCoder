use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;
use std::time::{Duration, Instant};

use regex::Regex;
use rusqlite::{Connection, OpenFlags, OptionalExtension};

const ERROR_STEP: i64 = 17;
const CHECKPOINT_STEP: i64 = 23;
const MAX_CHECKPOINTS: i64 = 65_536;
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

#[derive(Clone, Copy, PartialEq, Eq)]
struct Identity(u64, u64);

#[derive(Clone)]
pub(super) struct SessionBaseline {
    path: PathBuf,
    identity: Option<Identity>,
    last_step: Option<i64>,
}

pub(super) struct NativeFailure {
    pub(super) message: String,
    pub(super) quota_exhausted: bool,
}

type ReadResult<T> = Result<T, &'static str>;

impl SessionBaseline {
    pub(super) async fn capture(profile: &Path, session: &str) -> ReadResult<Self> {
        if session.is_empty()
            || session.len() > 128
            || !session
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
        {
            return Err("invalid session identity");
        }
        let path = profile
            .join("antigravity-cli/conversations")
            .join(format!("{session}.db"));
        tokio::task::spawn_blocking(move || {
            let identity =
                identity(&path).map_err(|_| "cannot identify native session database")?;
            let last_step = if let Some(identity) = identity {
                let db =
                    open(&path).map_err(|_| "cannot open native session database read-only")?;
                let last_step = if has_steps(&db)? {
                    db.query_row("SELECT max(idx) FROM steps", [], |row| row.get(0))
                        .map_err(|_| "cannot read native session baseline")?
                } else {
                    None
                };
                verify_identity(&path, identity)?;
                last_step
            } else {
                None
            };
            Ok(Self {
                path,
                identity,
                last_step,
            })
        })
        .await
        .map_err(|_| "native session baseline task failed")?
    }

    pub(super) fn initial_cursor(&self) -> i64 {
        self.last_step.unwrap_or(i64::MIN)
    }

    pub(super) async fn checkpoints(&self, after: Option<i64>) -> ReadResult<Vec<i64>> {
        let baseline = self.clone();
        tokio::task::spawn_blocking(move || {
            baseline.read(|db| {
                let mut statement = db.prepare(
                    "SELECT idx FROM steps WHERE step_type = ?1 AND idx > ?2 ORDER BY idx LIMIT ?3"
                ).map_err(|_| "cannot prepare native checkpoint query")?;
                let rows = statement
                    .query_map(
                        rusqlite::params![
                            CHECKPOINT_STEP,
                            after.unwrap_or_else(|| baseline.initial_cursor()),
                            MAX_CHECKPOINTS + 1
                        ],
                        |row| row.get(0),
                    )
                    .map_err(|_| "cannot query native checkpoints")?;
                let checkpoints = rows
                    .collect::<rusqlite::Result<Vec<_>>>()
                    .map_err(|_| "cannot read native checkpoints within limits")?;
                if checkpoints.len() > MAX_CHECKPOINTS as usize {
                    return Err("native checkpoint count exceeds read limit");
                }
                Ok(checkpoints)
            })
        })
        .await
        .map_err(|_| "native checkpoint read task failed")?
    }

    pub(super) async fn failure(self) -> Option<NativeFailure> {
        tokio::task::spawn_blocking(move || {
            self.read(|db| {
                let last: Option<(i64, Option<Vec<u8>>)> = db
                    .query_row(
                        "SELECT step_type, CASE WHEN step_type = ?1 THEN substr(CAST(step_payload AS BLOB), 1, ?2) END
                         FROM steps WHERE idx > ?3 ORDER BY idx DESC LIMIT 1",
                        rusqlite::params![ERROR_STEP, MAX_PAYLOAD_BYTES, self.last_step.unwrap_or(i64::MIN)],
                        |row| Ok((row.get(0)?, row.get(1)?)),
                    )
                    .optional()
                    .map_err(|_| "cannot read native turn outcome")?;
                Ok(last.filter(|(step_type, _)| *step_type == ERROR_STEP).map(|(_, payload)| {
                    let text = String::from_utf8_lossy(payload.as_deref().unwrap_or_default());
                    parse_failure(&text)
                }))
            })
            .ok()
            .flatten()
        })
        .await
        .ok()
        .flatten()
    }

    fn read<T>(&self, query: impl FnOnce(&Connection) -> ReadResult<T>) -> ReadResult<T> {
        let found = identity(&self.path)
            .map_err(|_| "cannot identify native session database")?
            .ok_or("native session database is missing")?;
        if self.identity.is_some_and(|identity| identity != found) {
            return Err("native session database changed identity");
        }
        let db = open(&self.path).map_err(|_| "cannot open native session database read-only")?;
        if !has_steps(&db)? {
            return Err("native session database has no steps table");
        }
        let result = query(&db)?;
        verify_identity(&self.path, found)?;
        Ok(result)
    }
}

fn verify_identity(path: &Path, expected: Identity) -> ReadResult<()> {
    match identity(path) {
        Ok(Some(found)) if found == expected => Ok(()),
        _ => Err("native session database changed identity"),
    }
}

fn has_steps(db: &Connection) -> ReadResult<bool> {
    db.query_row(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'steps'",
        [],
        |_| Ok(()),
    )
    .optional()
    .map(|found| found.is_some())
    .map_err(|_| "cannot inspect native session database schema")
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
    let message = API_ERROR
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
    NativeFailure {
        message,
        quota_exhausted,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn checkpoints_are_new_ordered_and_resume_after_the_cursor() {
        let home = tempfile::tempdir().unwrap();
        let directory = home.path().canonicalize().unwrap();
        let conversations = directory.join("antigravity-cli/conversations");
        std::fs::create_dir_all(&conversations).unwrap();
        let db = Connection::open(conversations.join("fixture.db")).unwrap();
        let baseline = SessionBaseline::capture(&directory, "fixture")
            .await
            .unwrap();
        assert_eq!(
            baseline.checkpoints(None).await.unwrap_err(),
            "native session database has no steps table"
        );
        db.execute_batch(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB);
             CREATE INDEX idx_steps_step_type ON steps (step_type);
             INSERT INTO steps VALUES (1, 23, NULL), (2, 132, NULL);",
        )
        .unwrap();
        let baseline = SessionBaseline::capture(&directory, "fixture")
            .await
            .unwrap();
        db.execute_batch("INSERT INTO steps VALUES (6, 23, NULL), (3, 23, NULL), (4, 17, NULL)")
            .unwrap();
        assert_eq!(baseline.checkpoints(None).await.unwrap(), [3, 6]);
        assert_eq!(baseline.checkpoints(Some(3)).await.unwrap(), [6]);
        assert!(baseline.checkpoints(Some(6)).await.unwrap().is_empty());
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
        assert_eq!(failure.message, "Gemini credits are exhausted");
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
                .is_err()
        );
    }
}
