use std::io::Read;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;
use std::sync::Arc;

const MAXIMUM_FILES: usize = 512;
const MAXIMUM_BYTES: u64 = 8 * 1024 * 1024;
const SNIFFED_BYTES: usize = 8000;

pub(super) struct Budget {
    files: usize,
    bytes: u64,
}

impl Default for Budget {
    fn default() -> Self {
        Self {
            files: MAXIMUM_FILES,
            bytes: MAXIMUM_BYTES,
        }
    }
}

impl Budget {
    pub(super) fn take(&mut self, bytes: u64) -> bool {
        if self.files == 0 || bytes > self.bytes {
            return false;
        }
        self.files -= 1;
        self.bytes -= bytes;
        true
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Content {
    Absent,
    Text(Arc<[u8]>),
    Binary(blake3::Hash),
    Unread(blake3::Hash),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Stamp {
    pub(super) changed_at: i128,
    modified_at: i128,
    file: u64,
    bytes: u64,
    mode: u32,
}

impl Stamp {
    pub(super) fn of(path: &Path) -> Option<Self> {
        let metadata = std::fs::symlink_metadata(path).ok()?;
        let nanoseconds =
            |seconds: i64, rest: i64| i128::from(seconds) * 1_000_000_000 + i128::from(rest);
        Some(Self {
            changed_at: nanoseconds(metadata.ctime(), metadata.ctime_nsec()),
            modified_at: nanoseconds(metadata.mtime(), metadata.mtime_nsec()),
            file: metadata.ino(),
            bytes: metadata.len(),
            mode: metadata.mode(),
        })
    }
}

fn is_binary(bytes: &[u8]) -> bool {
    bytes[..bytes.len().min(SNIFFED_BYTES)].contains(&0)
}

impl Content {
    pub(super) fn of(bytes: Vec<u8>) -> Self {
        if is_binary(&bytes) {
            Self::Binary(blake3::hash(&bytes))
        } else {
            Self::Text(bytes.into())
        }
    }

    pub(super) fn unread(identity: &[u8]) -> Self {
        Self::Unread(blake3::hash(identity))
    }

    pub(super) fn read(path: &Path, budget: &mut Budget) -> Self {
        let Ok(metadata) = std::fs::symlink_metadata(path) else {
            return Self::Absent;
        };
        if metadata.is_symlink() {
            return std::fs::read_link(path).map_or(Self::Absent, |target| {
                Self::Text(target.as_os_str().as_bytes().into())
            });
        }
        if !metadata.is_file() {
            return Self::Absent;
        }
        let identity = format!("{:?}", Stamp::of(path));
        let opened = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC)
            .open(path);
        let Ok(file) = opened else {
            return Self::unread(identity.as_bytes());
        };
        let listed = budget.take(metadata.len());
        let limit = if listed {
            metadata.len() + 1
        } else {
            SNIFFED_BYTES as u64
        };
        let mut bytes = Vec::new();
        match file.take(limit).read_to_end(&mut bytes) {
            Ok(_) if listed && bytes.len() as u64 == metadata.len() => Self::of(bytes),
            Ok(_) if is_binary(&bytes) => Self::Binary(blake3::hash(identity.as_bytes())),
            _ => Self::unread(identity.as_bytes()),
        }
    }

    pub(super) fn retained_bytes(&self) -> usize {
        match self {
            Self::Text(bytes) => bytes.len(),
            _ => 0,
        }
    }
}
