use std::process::Stdio;
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdout, Command};
use tokio::sync::{Semaphore, SemaphorePermit};
use tokio::task::JoinHandle;
use tokio::time::{Instant, timeout_at};

use super::visuals::Published;

const HELPER: &str = "rc-visual-preview";
const TIMEOUT: Duration = Duration::from_secs(15);
const TRY_WAIT: Duration = Duration::from_secs(20);
const TRY_TIMEOUT: Duration = Duration::from_secs(75);
const MAX_JPEG_BYTES: usize = 4 * 1024 * 1024;
const MAX_LOG_BYTES: usize = 6000;
const LOG_CUT: &str = "\n- (some later lines are left out)";
static RENDERS: Semaphore = Semaphore::const_new(2);
static TRIES: Semaphore = Semaphore::const_new(2);

pub(crate) struct Preview {
    pub(crate) summary: String,
    pub(crate) jpeg_base64: String,
    pub(crate) audit: Value,
}

#[derive(Debug)]
pub(crate) struct PreviewError {
    category: &'static str,
    message: String,
}

impl PreviewError {
    fn new(category: &'static str, message: impl Into<String>) -> Self {
        Self {
            category,
            message: message.into(),
        }
    }

    pub(crate) fn audit(&self) -> Value {
        json!({"failure": self.category})
    }
}

impl std::fmt::Display for PreviewError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Report {
    image: String,
    width: u32,
    heights: [u32; 2],
    inline_limit: u32,
    captured_height: u32,
    content_width: u32,
    visible: bool,
    loaded: bool,
    problems: Vec<Problem>,
    run_calls: usize,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Problem {
    kind: String,
    message: String,
    location: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum SavedState {
    Known { json: Option<String> },
    Unavailable {},
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Commands {
    Server {
        url: String,
        token: String,
        directory: String,
    },
    Refused {
        reason: String,
    },
}

#[derive(Serialize)]
pub(crate) struct Script<'a> {
    pub(crate) source: &'a str,
    pub(crate) commands: Commands,
}

#[derive(Default)]
pub(crate) struct Attempt {
    pub(crate) failure: Option<String>,
    pub(crate) log: String,
    pub(crate) shots: Vec<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Request<'a> {
    digest: &'a str,
    blobs: std::path::PathBuf,
    document: &'a str,
    state: SavedState,
    #[serde(skip_serializing_if = "Option::is_none")]
    script: Option<Script<'a>>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
enum TryMessage {
    Log { line: String },
    Shot { image: String },
    Finished { failure: Option<String> },
}

async fn admitted(
    slots: &'static Semaphore,
    wait: Duration,
) -> Result<SemaphorePermit<'static>, PreviewError> {
    tokio::time::timeout(wait, slots.acquire())
        .await
        .map_err(|_| PreviewError::new("busy", "other previews kept this Mac busy"))?
        .map_err(|_| PreviewError::new("busy", "previews are shutting down"))
}

struct Helper {
    child: Child,
    lines: Lines<BufReader<ChildStdout>>,
    errors: JoinHandle<String>,
}

impl Helper {
    async fn launch(
        published: &Published,
        state: SavedState,
        script: Option<Script<'_>>,
    ) -> Result<Self, PreviewError> {
        let unavailable =
            |error: &dyn std::fmt::Display| PreviewError::new("spawn", error.to_string());
        let request = Request {
            digest: &published.hash,
            blobs: crate::config::HostPaths::from_env()
                .map_err(|error| PreviewError::new("paths", error.to_string()))?
                .state("visuals/blobs"),
            document: std::str::from_utf8(&published.bytes).map_err(|error| unavailable(&error))?,
            state,
            script,
        };
        let request = serde_json::to_vec(&request).map_err(|error| unavailable(&error))?;
        let helper = std::env::current_exe()
            .map_err(|error| PreviewError::new("helper_missing", error.to_string()))?
            .with_file_name(HELPER);
        let mut child = Command::new(helper)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(|error| match error.kind() {
                std::io::ErrorKind::NotFound => {
                    PreviewError::new("helper_missing", "this gateway build has no preview helper")
                }
                _ => unavailable(&error),
            })?;
        let (Some(mut stdin), Some(stdout), Some(mut stderr)) =
            (child.stdin.take(), child.stdout.take(), child.stderr.take())
        else {
            return Err(PreviewError::new("spawn", "the helper has no pipes"));
        };
        let errors = tokio::spawn(async move {
            let mut text = Vec::new();
            let _ = stderr.read_to_end(&mut text).await;
            String::from_utf8_lossy(&text).into_owned()
        });
        stdin
            .write_all(&request)
            .await
            .map_err(|error| PreviewError::new("helper", error.to_string()))?;
        drop(stdin);
        Ok(Self {
            child,
            lines: BufReader::new(stdout).lines(),
            errors,
        })
    }

    async fn next(&mut self) -> Result<String, PreviewError> {
        let failed = |error: std::io::Error| PreviewError::new("helper", error.to_string());
        if let Some(line) = self.lines.next_line().await.map_err(failed)? {
            return Ok(line);
        }
        self.child.wait().await.map_err(failed)?;
        let errors = (&mut self.errors).await.unwrap_or_default();
        let reason = errors.trim().lines().last().unwrap_or("the helper failed");
        Err(PreviewError::new(
            "render",
            reason.chars().take(300).collect::<String>(),
        ))
    }
}

fn verified_jpeg(image: &str) -> Result<usize, PreviewError> {
    let jpeg = STANDARD
        .decode(image)
        .map_err(|error| PreviewError::new("report", error.to_string()))?;
    if jpeg.len() > MAX_JPEG_BYTES || !jpeg.starts_with(&[0xFF, 0xD8]) {
        return Err(PreviewError::new("report", "the helper returned no JPEG"));
    }
    Ok(jpeg.len())
}

pub(crate) async fn render(
    published: &Published,
    state: SavedState,
) -> Result<Preview, PreviewError> {
    let queued = Instant::now();
    let _permit = admitted(&RENDERS, TIMEOUT).await?;
    let started = Instant::now();
    let line = timeout_at(started + TIMEOUT, async {
        Helper::launch(published, state, None).await?.next().await
    })
    .await
    .map_err(|_| PreviewError::new("timeout", "rendering took longer than 15 seconds"))??;
    let report: Report = serde_json::from_str(&line)
        .map_err(|error| PreviewError::new("report", error.to_string()))?;
    let jpeg_bytes = verified_jpeg(&report.image)?;
    let audit = json!({
        "waitMs": started.duration_since(queued).as_millis() as u64,
        "ms": started.elapsed().as_millis() as u64,
        "heights": report.heights,
        "contentWidth": report.content_width,
        "visible": report.visible,
        "loaded": report.loaded,
        "problems": report.problems.len(),
        "jpegBytes": jpeg_bytes,
    });
    Ok(Preview {
        summary: summary(&report),
        jpeg_base64: report.image,
        audit,
    })
}

pub(crate) async fn attempt(
    published: &Published,
    state: SavedState,
    script: Script<'_>,
    attempt: &mut Attempt,
) -> Result<(), PreviewError> {
    let _permit = admitted(&TRIES, TRY_WAIT).await?;
    timeout_at(Instant::now() + TRY_TIMEOUT, async {
        let mut helper = Helper::launch(published, state, Some(script)).await?;
        loop {
            let line = helper.next().await?;
            let message = serde_json::from_str(&line)
                .map_err(|error| PreviewError::new("report", error.to_string()))?;
            match message {
                TryMessage::Log { line } => {
                    if attempt.log.len() + line.len() < MAX_LOG_BYTES {
                        attempt.log.push_str("\n- ");
                        attempt.log.push_str(&line);
                    } else if !attempt.log.ends_with(LOG_CUT) {
                        attempt.log.push_str(LOG_CUT);
                    }
                }
                TryMessage::Shot { image } => {
                    verified_jpeg(&image)?;
                    attempt.shots.push(image);
                }
                TryMessage::Finished { failure } => {
                    attempt.failure = failure;
                    return Ok(());
                }
            }
        }
    })
    .await
    .map_err(|_| PreviewError::new("timeout", "the try took longer than 75 seconds"))?
}

fn summary(report: &Report) -> String {
    let [light, dark] = report.heights;
    let tallest = light.max(dark);
    let heights = if light == dark {
        format!("{light}pt tall")
    } else {
        format!("{light}pt and {dark}pt tall")
    };
    let mut lines = vec![format!(
        "Preview of the visual in light | dark at {}pt wide, {heights}.",
        report.width
    )];
    if report.captured_height < tallest {
        lines.push(format!(
            "The render shows the top {}pt.",
            report.captured_height
        ));
    }
    if report.content_width > report.width {
        lines.push(format!(
            "Content is {}pt wide, so a {}pt phone clips it.",
            report.content_width, report.width
        ));
    }
    if !report.loaded {
        lines.push("Some resources were still loading after 4 seconds.".into());
    }
    if !report.visible {
        lines.push("The page was hidden on this Mac, so animation and timers did not run.".into());
    }
    if report.problems.is_empty() {
        lines.push("No script errors or failed loads.".into());
    } else {
        lines.push("Problems:".into());
        lines.extend(
            report
                .problems
                .iter()
                .map(|problem| match &problem.location {
                    Some(location) => {
                        format!("- {} at {location}: {}", problem.kind, problem.message)
                    }
                    None => format!("- {}: {}", problem.kind, problem.message),
                }),
        );
    }
    if report.run_calls > 0 {
        let unit = if report.run_calls == 1 {
            "time"
        } else {
            "times"
        };
        lines.push(format!(
            "Preview note: the page called run() {} {unit}; commands do not run in the preview.",
            report.run_calls
        ));
    }
    lines.push("Check it and republish if anything looks wrong.".into());
    let advice = if tallest <= report.inline_limit {
        "Inline. The user sees the page itself where you put the marker, so the ! line below is normally the whole reply. If they asked a question or need to decide something, also answer it in a sentence or two of text, because an answer that exists only inside a page is easy to miss. Put any longer explanation inside the page. Leave out introductions, recaps, usage tips and file links."
    } else {
        "Opens separately. Give one useful takeaway and put the ! line below on its own line where the reader can open the details."
    };
    lines.push(format!(
        "Phone estimate ({}pt cutoff, actual fit depends on the window): {advice}",
        report.inline_limit
    ));
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn report(problems: Vec<Problem>) -> Report {
        Report {
            image: String::new(),
            width: 360,
            heights: [4000, 4000],
            inline_limit: 1800,
            captured_height: 3136,
            content_width: 500,
            visible: false,
            loaded: false,
            problems,
            run_calls: 0,
        }
    }

    #[test]
    fn summary_names_every_finding_the_render_made() {
        let summary = summary(&report(vec![
            Problem {
                kind: "error".into(),
                message: "ReferenceError: Can't find variable: chart".into(),
                location: Some("line 13:15".into()),
            },
            Problem {
                kind: "resource".into(),
                message: "img https://example.com/a.png".into(),
                location: None,
            },
        ]));
        assert_eq!(
            summary,
            "Preview of the visual in light | dark at 360pt wide, 4000pt tall.\n\
             The render shows the top 3136pt.\n\
             Content is 500pt wide, so a 360pt phone clips it.\n\
             Some resources were still loading after 4 seconds.\n\
             The page was hidden on this Mac, so animation and timers did not run.\n\
             Problems:\n\
             - error at line 13:15: ReferenceError: Can't find variable: chart\n\
             - resource: img https://example.com/a.png\n\
             Check it and republish if anything looks wrong.\n\
             Phone estimate (1800pt cutoff, actual fit depends on the window): Opens separately. Give one useful takeaway and put the ! line below on its own line where the reader can open the details."
        );
    }
}
