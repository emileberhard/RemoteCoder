use futures_util::{StreamExt, stream};
use std::fs::OpenOptions;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

use std::time::Duration;

use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::time::Instant;

use super::visual_bundle::LocalMedia;
use super::visual_images::{Admission, ImageError, Preparation};
use super::visual_store::{Bundle, ENTRY_LIMIT, command_scope, mime, read_stable};
use crate::config::HostPaths;

pub(crate) const MAX_HTML_BYTES: usize = 2 * 1024 * 1024;
const PUBLISH_DEADLINE: Duration = Duration::from_secs(120);
const MAX_TITLE_BYTES: usize = 200;
const MAX_SCRIPT_BYTES: usize = 64 * 1024;
static SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Arguments {
    html: Option<String>,
    path: Option<PathBuf>,
    title: String,
    r#try: Option<String>,
}

#[derive(Debug, PartialEq, Deserialize)]
#[serde(try_from = "Arguments")]
pub(crate) struct PublishVisual {
    source: Source,
    title: String,
    script: Option<String>,
}

#[derive(Debug, PartialEq)]
enum Source {
    Html(String),
    Path(PathBuf),
}

impl TryFrom<Arguments> for PublishVisual {
    type Error = &'static str;

    fn try_from(arguments: Arguments) -> Result<Self, Self::Error> {
        let source = match (arguments.html, arguments.path) {
            (Some(html), None) => Source::Html(html),
            (None, Some(path)) => Source::Path(path),
            _ => return Err("publish_visual needs exactly one of html or path"),
        };
        Ok(Self {
            source,
            title: arguments.title,
            script: arguments.r#try,
        })
    }
}

impl PublishVisual {
    pub(crate) fn validate(&self) -> Result<()> {
        match &self.source {
            Source::Html(html) => ensure!(
                !html.trim().is_empty() && html.len() <= MAX_HTML_BYTES,
                "publish_visual html must be non-empty and at most 2 MiB"
            ),
            Source::Path(path) => {
                ensure!(path.is_absolute(), "publish_visual needs an absolute path")
            }
        }
        ensure!(
            valid_title(&self.title),
            "publish_visual title must contain 1–200 UTF-8 bytes without control characters"
        );
        ensure!(
            self.script.as_ref().is_none_or(|script| {
                !script.trim().is_empty() && script.len() <= MAX_SCRIPT_BYTES
            }),
            "publish_visual try must be a non-empty script of at most 64 KiB"
        );
        Ok(())
    }

    pub(crate) fn audit(&self) -> serde_json::Value {
        let mut audit = json!({"titleBytes": self.title.len()});
        match &self.source {
            Source::Html(html) => audit["htmlBytes"] = json!(html.len()),
            Source::Path(path) => audit["pathBytes"] = json!(path.as_os_str().len()),
        }
        if let Some(script) = &self.script {
            audit["tryBytes"] = json!(script.len());
        }
        audit
    }

    pub(crate) fn script(&self) -> Option<&str> {
        self.script.as_deref()
    }

    pub(crate) async fn publish(
        self,
        command_thread: Option<String>,
    ) -> Result<Published, PublishError> {
        let paths = HostPaths::from_env()
            .map_err(|error| PublishError::new("host", format!("{error:#}")))?;
        self.publish_to(paths, command_thread).await
    }

    async fn publish_to(
        self,
        paths: HostPaths,
        command_thread: Option<String>,
    ) -> Result<Published, PublishError> {
        let deadline = Instant::now() + PUBLISH_DEADLINE;
        self.validate()
            .map_err(|error| PublishError::new("arguments", format!("{error:#}")))?;
        let Self { source, title, .. } = self;
        let _slot = tokio::time::timeout_at(deadline, SLOTS.acquire())
            .await
            .map_err(|_| PublishError::new("capacity", "Timed out waiting for other publications"))?
            .map_err(|_| PublishError::new("capacity", "Visual store closed"))?;
        let mut audit = json!({});
        let bundle = match source {
            Source::Html(html) => single(&paths, html, None, deadline, &mut audit).await?,
            Source::Path(path) => {
                let info = tokio::fs::symlink_metadata(&path)
                    .await
                    .map_err(|e| PublishError::new("source", e.to_string()))?;
                if info.is_dir() {
                    blocking(move || {
                        let parent = path
                            .parent()
                            .context("Select a static output directory")?
                            .canonicalize()?;
                        Bundle::folder(
                            &parent.join(path.file_name().context("Invalid source directory")?),
                        )
                    })
                    .await?
                } else {
                    let (html, path) = blocking(move || {
                        Ok((String::from_utf8(read_source(&path, ENTRY_LIMIT)?)?, path))
                    })
                    .await?;
                    single(&paths, html, Some(path), deadline, &mut audit).await?
                }
            }
        };
        let directory = paths.state("visuals");
        let scope = command_thread.map(|thread| command_scope(&thread, &title));
        let (hash, bytes, total) = blocking(move || bundle.commit(&paths, scope)).await?;
        audit["visualBytes"] = json!(total);
        Ok(Published {
            embed: embed(&title, &hash),
            path: directory.join(format!("{hash}.json")),
            title,
            audit,
            hash,
            bytes,
        })
    }
}

pub(crate) fn valid_title(title: &str) -> bool {
    !title.trim().is_empty()
        && title.len() <= MAX_TITLE_BYTES
        && !title.chars().any(char::is_control)
}

pub(crate) const REPLY_MARKER: &str = "Reply marker:";

pub(crate) fn embed_parts(line: &str) -> Option<(&str, &str)> {
    let (title, digest) = line
        .trim()
        .strip_prefix("![")?
        .strip_suffix(')')?
        .rsplit_once("](rc-visual:")?;
    (digest.len() == 64
        && digest
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)))
    .then_some((title, digest))
}

pub(crate) fn embed(title: &str, hash: &str) -> String {
    let title = title
        .replace('\\', "\\\\")
        .replace('[', "\\[")
        .replace(']', "\\]");
    format!("![{title}](rc-visual:{hash})")
}

pub(crate) struct Published {
    pub(crate) embed: String,
    pub(crate) title: String,
    pub(crate) path: PathBuf,
    pub(crate) audit: Value,
    pub(crate) hash: String,
    pub(crate) bytes: Vec<u8>,
}

#[derive(Debug)]
pub(crate) struct PublishError {
    category: &'static str,
    message: String,
}

impl PublishError {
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

impl std::fmt::Display for PublishError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T> + Send + 'static,
) -> Result<T, PublishError> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|e| PublishError::new("worker", e.to_string()))?
        .map_err(|e| PublishError::new("bundle", format!("{e:#}")))
}

fn read_source(path: &Path, limit: usize) -> Result<Vec<u8>> {
    read_stable(
        OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)?,
        limit,
    )
}

async fn single(
    paths: &HostPaths,
    html: String,
    file: Option<PathBuf>,
    deadline: Instant,
    audit: &mut Value,
) -> Result<Bundle, PublishError> {
    let (html, media) = blocking(move || {
        let media = LocalMedia::find(&html, file.as_deref()).map_err(anyhow::Error::msg)?;
        Ok((html, media))
    })
    .await?;
    *audit = json!({"htmlBytes":html.len(),"media":media.paths().len(),"occurrences":media.occurrences()});
    let mut bundle = Bundle::new();
    if media.paths().is_empty() {
        return blocking(move || {
            bundle.insert("index.html".into(), html.into_bytes())?;
            Ok(bundle)
        })
        .await;
    }
    let unavailable = |e: ImageError| PublishError::new(e.category(), e.to_string());
    let raw_media = |kind: &str| {
        kind.starts_with("video/")
            || kind.starts_with("audio/")
            || matches!(
                kind,
                "image/svg+xml" | "image/avif" | "image/webp" | "image/x-icon"
            )
            || (!cfg!(target_os = "macos") && kind.starts_with("image/"))
    };
    let preparation = if cfg!(target_os = "macos")
        && media
            .paths()
            .iter()
            .any(|path| !raw_media(mime(&path.to_string_lossy())))
    {
        let admission = Admission::try_new().ok_or_else(|| unavailable(ImageError::Busy))?;
        Some(
            Preparation::admit(&admission, paths, deadline)
                .await
                .map_err(unavailable)?,
        )
    } else {
        None
    };
    let mut urls = Vec::new();
    let mut errors = Vec::new();
    let mut converted = 0;
    {
        let mut assets = stream::iter(media.paths().iter().cloned())
            .map(|path| {
                let preparation = preparation.clone();
                async move {
                    let kind = mime(&path.to_string_lossy());
                    let result = if raw_media(kind) {
                        let src = path.clone();
                        let limit = if kind.starts_with("image/") {
                            16 << 20
                        } else {
                            256 << 20
                        };
                        blocking(move || {
                            Ok((
                                src.extension()
                                    .and_then(|e| e.to_str())
                                    .unwrap_or_default()
                                    .to_ascii_lowercase(),
                                read_source(&src, limit)?,
                                false,
                            ))
                        })
                        .await
                    } else if let Some(preparation) = preparation {
                        preparation
                            .prepare(&path, deadline)
                            .await
                            .map(|image| {
                                (
                                    image.mime.trim_start_matches("image/").to_owned(),
                                    image.bytes,
                                    image.converted,
                                )
                            })
                            .map_err(unavailable)
                    } else {
                        Err(PublishError::new(
                            "format",
                            "Convert to a browser image format before publishing",
                        ))
                    };
                    (path, result)
                }
            })
            .buffered(4);
        while let Some((path, result)) = assets.next().await {
            match result {
                Ok((ext, data, changed)) => {
                    let name = format!("_assets/{}.{}", urls.len(), ext);
                    if let Err(e) = bundle.insert(name.clone(), data) {
                        errors.push(format!("{}: {e}", path.display()));
                        break;
                    }
                    urls.push(name);
                    converted += usize::from(changed);
                }
                Err(e) => errors.push(format!("{}: {e}", path.display())),
            }
        }
    }
    if !errors.is_empty() {
        return Err(PublishError::new("media", errors.join("\n")));
    }
    audit["converted"] = json!(converted);
    blocking(move || {
        bundle.insert("index.html".into(), media.rewrite(&html, &urls))?;
        Ok(bundle)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::super::visual_store::{Resource, resolve};
    use super::*;
    #[test]
    fn arguments_are_strict_and_title_cannot_break_the_embed() {
        let decode = |value| serde_json::from_value::<PublishVisual>(value);
        for value in [
            serde_json::json!({"path":"/tmp/a.html"}),
            serde_json::json!({"path":"/tmp/a.html","title":"a","extra":true}),
            serde_json::json!({"path":7,"title":"a"}),
            serde_json::json!({"title":"a"}),
            serde_json::json!({"html":"<p>a</p>","path":"/tmp/a.html","title":"a"}),
        ] {
            assert!(decode(value).is_err());
        }
        for value in [
            serde_json::json!({"path":"relative","title":"a"}),
            serde_json::json!({"path":"/tmp/a.html","title":" "}),
            serde_json::json!({"path":"/tmp/a.html","title":"line\nnext"}),
            serde_json::json!({"html":" ","title":"a"}),
            serde_json::json!({"html":"a".repeat(MAX_HTML_BYTES + 1),"title":"a"}),
        ] {
            assert!(decode(value).unwrap().validate().is_err());
        }
        let inline = decode(serde_json::json!({"html":"<p>a</p>","title":"a"})).unwrap();
        inline.validate().unwrap();
        assert_eq!(
            inline.audit(),
            serde_json::json!({"htmlBytes":8,"titleBytes":1})
        );
        assert!(
            decode(serde_json::json!({"path":"/tmp/a.html","title":"a".repeat(201)}))
                .unwrap()
                .validate()
                .is_err()
        );
        let visual = decode(serde_json::json!({"path":"/tmp/a.html","title":r"a[b]\c"})).unwrap();
        visual.validate().unwrap();
        assert_eq!(embed(&visual.title, "abc"), r"![a\[b\]\\c](rc-visual:abc)");
        assert_eq!(
            visual.audit(),
            serde_json::json!({"pathBytes":11,"titleBytes":6})
        );
    }

    async fn publish(paths: &HostPaths, path: &Path) -> Result<Published, PublishError> {
        PublishVisual {
            title: "Album".into(),
            source: Source::Path(path.into()),
            script: None,
        }
        .publish_to(paths.clone(), None)
        .await
    }
    #[tokio::test]
    async fn caption_edits_reuse_media_and_old_versions_outlive_the_source() {
        let home = tempfile::tempdir().unwrap();
        let paths = HostPaths::from_home(home.path().canonicalize().unwrap()).unwrap();
        let source = tempfile::tempdir().unwrap();
        let dir = source.path();
        for index in 0..3 {
            std::fs::write(dir.join(format!("{index}.jpg")), [index]).unwrap();
        }
        let page = dir.join("index.html");
        std::fs::write(&page, "<p>First</p>").unwrap();
        let first = publish(&paths, dir).await.unwrap();
        assert_eq!(publish(&paths, dir).await.unwrap().hash, first.hash);
        std::fs::write(&page, "<p>Second</p>").unwrap();
        let second = publish(&paths, dir).await.unwrap();
        assert_ne!(first.hash, second.hash);
        std::os::unix::fs::symlink(&page, dir.join("escape")).unwrap();
        assert!(publish(&paths, dir).await.is_err());
        drop(source);
        assert_eq!(
            std::fs::read_dir(paths.state("visuals/blobs"))
                .unwrap()
                .count(),
            5
        );
        assert!(
            resolve(&paths, &first.hash, Some("../index.html"))
                .unwrap()
                .is_none()
        );
        let Some(Resource::File(file, _, _)) =
            resolve(&paths, &first.hash, Some("index.html")).unwrap()
        else {
            panic!()
        };
        assert_eq!(read_stable(file, 100).unwrap(), b"<p>First</p>");
    }
    #[tokio::test]
    async fn single_page_keeps_video_and_reports_missing_files() {
        let home = tempfile::tempdir().unwrap();
        let paths = HostPaths::from_home(home.path().canonicalize().unwrap()).unwrap();
        let page = home.path().join("page.html");
        std::fs::write(
            &page,
            "<video src='a.mp4'></video><audio src='b.wav'></audio>",
        )
        .unwrap();
        let error = publish(&paths, &page).await.err().unwrap().message;
        assert!(error.contains("a.mp4") && error.contains("b.wav"));
        std::fs::write(home.path().join("a.mp4"), [1, 2]).unwrap();
        std::fs::write(home.path().join("b.wav"), [3]).unwrap();
        let published = publish(&paths, &page).await.unwrap();
        let Some(Resource::File(_, 2, mime)) =
            resolve(&paths, &published.hash, Some("_assets/0.mp4")).unwrap()
        else {
            panic!()
        };
        assert_eq!(mime, "video/mp4");
    }
}
