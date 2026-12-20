use super::content_store::{abandoned_temporary, is_digest};
use super::no_follow::{EntryKind, Root};
use crate::{config::HostPaths, ids::sha256_hex};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::File;
use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

pub(super) const MAX_FILES: usize = 2048;
pub(super) const ENTRY_LIMIT: usize = 16 << 20;
const VERSION_LIMIT: usize = 256 << 20;
const MANIFEST_LIMIT: usize = 4 << 20;
const HOST_LIMIT: u64 = 4 << 30;
const VERSIONS: usize = 65_536;
struct Inventory {
    directory: PathBuf,
    stamp: (SystemTime, SystemTime),
    bytes: u64,
    count: usize,
}

fn stamp(dir: &Path) -> Result<(SystemTime, SystemTime)> {
    Ok((
        dir.metadata()?.modified()?,
        dir.join("blobs").metadata()?.modified()?,
    ))
}

static TRANSACTION: Mutex<Option<Inventory>> = Mutex::new(None);

#[derive(Serialize, Deserialize)]
struct Manifest {
    version: u8,
    entry: String,
    files: BTreeMap<String, Asset>,
}
#[derive(Serialize, Deserialize)]
struct Asset {
    sha256: String,
    bytes: u64,
    mime: String,
}

pub(super) fn mime(name: &str) -> &'static str {
    match name
        .rsplit('.')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase()
        .as_str()
    {
        "html" | "htm" => "text/html",
        "js" | "mjs" => "text/javascript",
        "css" => "text/css",
        "json" | "map" => "application/json",
        "wasm" => "application/wasm",
        "svg" => "image/svg+xml",
        "avif" => "image/avif",
        "ico" => "image/x-icon",
        "webm" => "video/webm",
        "mp4" | "m4v" => "video/mp4",
        "mov" => "video/quicktime",
        "ogg" | "oga" => "audio/ogg",
        "m4a" => "audio/mp4",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "flac" => "audio/flac",
        "aac" => "audio/aac",
        "vtt" => "text/vtt",
        "woff" => "font/woff",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "otf" => "font/otf",
        "csv" => "text/csv",
        "txt" => "text/plain",
        "xml" => "application/xml",
        _ => super::tool_media::media_type_for_path(name).unwrap_or("application/octet-stream"),
    }
}

pub(super) struct Bundle {
    files: BTreeMap<String, Asset>,
    blobs: HashMap<String, Vec<u8>>,
    size: usize,
    normalized: HashSet<String>,
}

impl Bundle {
    pub(super) fn new() -> Self {
        Self {
            files: BTreeMap::new(),
            blobs: HashMap::new(),
            size: 0,
            normalized: HashSet::new(),
        }
    }
    pub(super) fn insert(&mut self, name: String, data: Vec<u8>) -> Result<()> {
        ensure!(self.files.len() < MAX_FILES, "More than {MAX_FILES} files");
        ensure!(
            name.len() <= 1024
                && !name.contains(['\\', ':'])
                && !name.chars().any(char::is_control)
                && name.split('/').all(|part| !matches!(part, "" | "." | "..")),
            "Invalid bundle path {name:?}"
        );
        let key = icu_normalizer::ComposingNormalizerBorrowed::new_nfc()
            .normalize(&name.to_lowercase())
            .into_owned();
        ensure!(
            self.normalized.insert(key),
            "Duplicate normalized path: {name}"
        );
        if name == "index.html" {
            ensure!(
                data.len() <= ENTRY_LIMIT,
                "Entry HTML is {} bytes, limit {ENTRY_LIMIT}",
                data.len()
            );
            super::visual_bundle::validate_html(std::str::from_utf8(&data)?)?;
        }
        let sha256 = sha256_hex(&data);
        let asset = Asset {
            mime: mime(&name).into(),
            bytes: data.len() as u64,
            sha256: sha256.clone(),
        };
        ensure!(
            self.files.insert(name, asset).is_none(),
            "Duplicate bundle path"
        );
        self.blobs.entry(sha256).or_insert_with(|| {
            self.size += data.len();
            data
        });
        ensure!(
            self.size <= VERSION_LIMIT,
            "{} unique bytes exceed {VERSION_LIMIT}",
            self.size
        );
        Ok(())
    }

    pub(super) fn folder(path: &Path) -> Result<Self> {
        let root = Root::open_existing(path)?;
        let mut pending = vec![path.to_owned()];
        let mut remaining = MAX_FILES * 2;
        let mut bundle = Self::new();
        let mut scanned = 0;
        while let Some(dir) = pending.pop() {
            let names = root.read_directory_bounded(&dir, remaining)?;
            remaining -= names.len();
            for name in names {
                let file = dir.join(name);
                let key = file
                    .strip_prefix(path)?
                    .to_str()
                    .context("Bundle paths must be UTF-8")?;
                match root.entry_kind(&file)? {
                    Some(EntryKind::Directory) => pending.push(file),
                    Some(EntryKind::File) => {
                        let opened = root.open_file(&file)?.context("Source file disappeared")?;
                        let bytes =
                            read_stable(opened, VERSION_LIMIT.min(1024 * 1024 * 1024 - scanned))
                                .with_context(|| format!("Reading {key}"))?;
                        scanned += bytes.len();
                        bundle.insert(key.to_owned(), bytes)?;
                    }
                    _ => anyhow::bail!("Only regular files and directories are supported: {key}"),
                }
            }
        }
        Ok(bundle)
    }

    pub(super) fn is_plain(&self) -> bool {
        self.files.len() == 1 && self.size <= super::visuals::MAX_HTML_BYTES
    }

    pub(super) fn commit(mut self, paths: &HostPaths) -> Result<(String, Vec<u8>, usize)> {
        ensure!(
            self.files.contains_key("index.html"),
            "Publish a static output folder containing index.html"
        );
        let plain = self.is_plain();
        let manifest = Manifest {
            version: if plain { 0 } else { 1 },
            entry: "index.html".into(),
            files: self.files,
        };
        let bytes = serde_json::to_vec(&manifest)?;
        let total = self.size + bytes.len();
        ensure!(
            bytes.len() <= MANIFEST_LIMIT && total <= VERSION_LIMIT,
            "Version is {total} bytes including {} manifest bytes, limit {VERSION_LIMIT}",
            bytes.len()
        );
        let (hash, extension, body) = if plain {
            let digest = manifest.files["index.html"].sha256.clone();
            let html = self.blobs.remove(&digest).context("Missing HTML")?;
            (digest, "html", html)
        } else {
            (sha256_hex(&bytes), "json", bytes)
        };
        let total = if plain { body.len() } else { total };
        let mut inventory = TRANSACTION
            .lock()
            .map_err(|_| anyhow::anyhow!("visual transaction failed"))?;
        let root = Root::open(paths.home())?;
        let dir = paths.state("visuals");
        let blobs = dir.join("blobs");
        root.ensure_directory(&blobs)?;
        let _lock = root.lock_file(&dir.join("store.lock"))?;
        let target = dir.join(format!("{hash}.{extension}"));
        let existing = verify_existing(&root, &target, &body)?;
        let mut missing = Vec::new();
        for (digest, data) in &self.blobs {
            let path = blobs.join(digest);
            if verify_existing(&root, &path, data)?.is_none() {
                missing.push((path, data));
            }
        }
        let added = missing
            .iter()
            .map(|(_, data)| data.len() as u64)
            .sum::<u64>()
            + if existing.is_none() {
                body.len() as u64
            } else {
                0
            };
        let before = stamp(&dir)?;
        let (used, count) = match inventory.take() {
            Some(i)
                if i.directory == dir
                    && i.stamp == before
                    && i.bytes + added <= HOST_LIMIT
                    && i.count < VERSIONS =>
            {
                (i.bytes + added, i.count + usize::from(existing.is_none()))
            }
            _ => reclaim(&root, &dir, &target, &self.blobs, total as u64, HOST_LIMIT)?,
        };
        for (path, data) in missing {
            root.write_read_only(&path, data)?;
        }
        if let Some(file) = existing {
            file.set_modified(SystemTime::now())?;
        } else {
            root.write_read_only(&target, &body)?;
        }
        *inventory = Some(Inventory {
            directory: dir.clone(),
            stamp: stamp(&dir)?,
            bytes: used,
            count,
        });
        Ok((hash, body, total))
    }
}

pub(super) fn read_stable(mut file: File, limit: usize) -> Result<Vec<u8>> {
    let before = file.metadata()?;
    ensure!(
        before.is_file() && before.len() <= limit as u64,
        "Expected a regular file up to {limit} bytes, got {} bytes",
        before.len()
    );
    let mut bytes = Vec::with_capacity(before.len() as usize);
    (&mut file).take(before.len() + 1).read_to_end(&mut bytes)?;
    ensure!(
        before.len() == bytes.len() as u64 && before.modified()? == file.metadata()?.modified()?,
        "Source changed while publishing"
    );
    Ok(bytes)
}

fn verify_existing(root: &Root, path: &Path, data: &[u8]) -> Result<Option<File>> {
    let Some(file) = root.open_file(path)? else {
        return Ok(None);
    };
    let meta = file.metadata()?;
    if meta.permissions().mode() & 0o777 != 0o400 || meta.len() != data.len() as u64 {
        return Ok(None);
    }
    let mut reader = &file;
    let mut block = [0; 65536];
    for expected in data.chunks(block.len()) {
        reader.read_exact(&mut block[..expected.len()])?;
        if expected != &block[..expected.len()] {
            return Ok(None);
        }
    }
    Ok(Some(file))
}

fn inventory(root: &Root, dir: &Path, limit: usize) -> Result<Vec<PathBuf>> {
    let mut paths = Vec::new();
    for name in root.read_directory_bounded(dir, limit)? {
        let path = dir.join(&name);
        if name.to_str().is_some_and(abandoned_temporary) {
            root.remove_file(&path)?;
        } else {
            paths.push(path);
        }
    }
    Ok(paths)
}

fn decode(bytes: &[u8], digest: &str) -> Result<Manifest> {
    ensure!(
        sha256_hex(bytes) == digest,
        "Visual manifest digest mismatch"
    );
    let manifest: Manifest = serde_json::from_slice(bytes)?;
    ensure!(
        manifest.version == 1
            && manifest
                .files
                .values()
                .all(|asset| is_digest(&asset.sha256)),
        "Invalid visual manifest"
    );
    Ok(manifest)
}

fn reclaim(
    root: &Root,
    dir: &Path,
    target: &Path,
    incoming: &HashMap<String, Vec<u8>>,
    mut total: u64,
    limit: u64,
) -> Result<(u64, usize)> {
    let mut versions = Vec::new();
    let mut refs: HashMap<String, (usize, u64)> = HashMap::new();
    for path in inventory(root, dir, VERSIONS + 4)? {
        if path == target {
            continue;
        }
        let Some(id) = path
            .file_stem()
            .and_then(|v| v.to_str())
            .filter(|v| is_digest(v))
        else {
            continue;
        };
        let kind = path.extension().and_then(|x| x.to_str());
        if !matches!(kind, Some("html" | "json")) {
            continue;
        }
        let f = root.open_file(&path)?.context("Missing version")?;
        let info = f.metadata()?;
        total += info.len();
        if kind == Some("json") {
            let Ok(manifest) = decode(&read_stable(f, MANIFEST_LIMIT)?, id) else {
                tracing::warn!(%id, "Invalid manifest omitted from the visual store");
                versions.push((info.modified()?, path, info.len(), false));
                continue;
            };
            for a in manifest.files.into_values() {
                if incoming.contains_key(&a.sha256) {
                    continue;
                }
                let entry = refs.entry(a.sha256).or_insert_with(|| {
                    total += a.bytes;
                    (0, a.bytes)
                });
                entry.0 += 1;
            }
        }
        let valid = kind == Some("json");
        versions.push((info.modified()?, path, info.len(), valid));
    }
    versions.sort_unstable();
    let mut count = versions.len() + 1;
    for (_, path, size, valid_manifest) in versions {
        if total <= limit && count <= VERSIONS {
            break;
        }
        if valid_manifest {
            let contents = root.read(&path)?.context("Missing version")?;
            for a in serde_json::from_slice::<Manifest>(&contents)?
                .files
                .into_values()
            {
                if let Some((n, len)) = refs.get_mut(&a.sha256) {
                    *n -= 1;
                    if *n == 0 {
                        total -= *len;
                    }
                }
            }
        }
        root.remove_file(&path)?;
        total -= size;
        count -= 1;
    }
    for path in inventory(root, &dir.join("blobs"), VERSIONS * MAX_FILES + 1)? {
        if let Some(key) = path
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|n| is_digest(n))
            && !incoming.contains_key(key)
            && refs.get(key).is_none_or(|(n, _)| *n == 0)
        {
            root.remove_file(&path)?;
        }
    }
    Ok((total, count))
}

pub(crate) enum Resource {
    Manifest(Vec<u8>),
    File(File, u64, String),
}

pub(crate) fn resolve(paths: &HostPaths, id: &str, name: Option<&str>) -> Result<Option<Resource>> {
    if !is_digest(id) {
        return Ok(None);
    }
    let dir = paths.state("visuals");
    if !dir.try_exists()? {
        return Ok(None);
    }
    let root = Root::open_existing(&dir)?;
    if let Some(file) = root.open_file(&dir.join(format!("{id}.json")))? {
        let bytes = read_stable(file, MANIFEST_LIMIT)?;
        let manifest = decode(&bytes, id)?;
        let Some(key) = name else {
            return Ok(Some(Resource::Manifest(bytes)));
        };
        let Some(asset) = manifest.files.get(key) else {
            return Ok(None);
        };
        let Some(body) = root.open_file(&dir.join("blobs").join(&asset.sha256))? else {
            return Ok(None);
        };
        ensure!(
            body.metadata()?.len() == asset.bytes,
            "Stored file length mismatch"
        );
        return Ok(Some(Resource::File(body, asset.bytes, asset.mime.clone())));
    }
    let Some(file) = root.open_file(&dir.join(format!("{id}.html")))? else {
        return Ok(None);
    };
    let bytes = file.metadata()?.len();
    ensure!(
        bytes <= super::visuals::MAX_HTML_BYTES as u64,
        "Invalid legacy visual"
    );
    match name {
        Some("index.html") => Ok(Some(Resource::File(file, bytes, "text/html".into()))),
        Some(_) => Ok(None),
        None => Ok(Some(Resource::Manifest(serde_json::to_vec(
            &serde_json::json!({"version":0,"entry":"index.html","files":{"index.html":{"sha256":id,"bytes":bytes,"mime":"text/html"}}}),
        )?))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pruning_preserves_shared_files_and_inflight_reads() {
        let home = tempfile::tempdir().unwrap();
        let paths = HostPaths::from_home(home.path().canonicalize().unwrap()).unwrap();
        let dir = paths.state("visuals");
        let commit = |label: &str| {
            let mut bundle = Bundle::new();
            bundle
                .insert("index.html".into(), format!("<p>{label}").into_bytes())
                .unwrap();
            bundle
                .insert("media/video.mp4".into(), vec![1, 2, 3])
                .unwrap();
            bundle.commit(&paths).unwrap()
        };
        let (id, _, _) = commit("old");
        let Some(Resource::File(handle, _, _)) = resolve(&paths, &id, Some("index.html")).unwrap()
        else {
            panic!()
        };
        File::open(dir.join(format!("{id}.json")))
            .unwrap()
            .set_modified(SystemTime::UNIX_EPOCH)
            .unwrap();
        let (new, _, size) = commit("new");
        let root = Root::open(paths.home()).unwrap();
        let stale = dir.join("blobs").join("a".repeat(64));
        root.write_read_only(&stale, b"orphan").unwrap();
        reclaim(
            &root,
            &dir,
            &dir.join("other"),
            &HashMap::new(),
            0,
            size as u64,
        )
        .unwrap();
        assert!(!stale.exists());
        assert_eq!(read_stable(handle, 64).unwrap(), b"<p>old");
        assert!(resolve(&paths, &id, None).unwrap().is_none());
        assert!(
            resolve(&paths, &new, Some("media/video.mp4"))
                .unwrap()
                .is_some()
        );
        assert_eq!(std::fs::read_dir(dir.join("blobs")).unwrap().count(), 2);
    }

    #[test]
    fn single_pages_are_readable_by_installed_clients() {
        let home = tempfile::tempdir().unwrap();
        let paths = HostPaths::from_home(home.path().canonicalize().unwrap()).unwrap();
        let mut bundle = Bundle::new();
        bundle
            .insert("index.html".into(), b"<p>test</p>".to_vec())
            .unwrap();
        let (id, body, _) = bundle.commit(&paths).unwrap();
        assert_eq!(id, sha256_hex(&body));
        assert_eq!(
            std::fs::read(paths.state(&format!("visuals/{id}.html"))).unwrap(),
            body
        );
    }

    #[test]
    fn old_html_is_a_single_file_without_a_rewrite() {
        let home = tempfile::tempdir().unwrap();
        let paths = HostPaths::from_home(home.path().canonicalize().unwrap()).unwrap();
        let bytes = b"<p>old</p>";
        let id = sha256_hex(bytes);
        let root = Root::open(paths.home()).unwrap();
        root.write_read_only(&paths.state(&format!("visuals/{id}.html")), bytes)
            .unwrap();
        let Some(Resource::Manifest(data)) = resolve(&paths, &id, None).unwrap() else {
            panic!()
        };
        let version: Manifest = serde_json::from_slice(&data).unwrap();
        assert_eq!(version.version, 0);
        assert_eq!(version.files["index.html"].sha256, id);
        assert!(resolve(&paths, &id, Some("other")).unwrap().is_none());
    }
}
