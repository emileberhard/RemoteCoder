use std::fs::Metadata;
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
    fn open(&mut self) -> bool {
        let allowed = self.files > 0;
        self.files -= usize::from(allowed);
        allowed
    }

    fn hold(&mut self, bytes: u64) -> bool {
        let allowed = bytes <= self.bytes;
        if allowed {
            self.bytes -= bytes;
        }
        allowed
    }

    pub(super) fn take(&mut self, bytes: u64) -> bool {
        self.open() && self.hold(bytes)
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
    is_file: bool,
    is_link: bool,
}

pub(super) struct Place {
    pub(super) stamp: Option<Stamp>,
    pub(super) changed_at: Option<i128>,
}

impl Stamp {
    pub(super) fn of(path: &Path) -> Option<Self> {
        Some(Self::from(&std::fs::symlink_metadata(path).ok()?))
    }

    pub(super) fn find(root: &Path, path: &str) -> Place {
        let mut place = root.to_owned();
        let mut nearest = Self::of(root);
        let mut names = path.split('/').peekable();
        while let Some(name) = names.next() {
            place.push(name);
            let Some(stamp) = Self::of(&place) else {
                break;
            };
            nearest = Some(stamp);
            if names.peek().is_none() {
                return Place {
                    stamp: nearest,
                    changed_at: Some(stamp.changed_at),
                };
            }
            if stamp.is_link {
                break;
            }
        }
        Place {
            stamp: None,
            changed_at: nearest.map(|stamp| stamp.changed_at),
        }
    }
}

impl From<&Metadata> for Stamp {
    fn from(metadata: &Metadata) -> Self {
        let nanoseconds =
            |seconds: i64, rest: i64| i128::from(seconds) * 1_000_000_000 + i128::from(rest);
        Self {
            changed_at: nanoseconds(metadata.ctime(), metadata.ctime_nsec()),
            modified_at: nanoseconds(metadata.mtime(), metadata.mtime_nsec()),
            file: metadata.ino(),
            bytes: metadata.len(),
            mode: metadata.mode(),
            is_file: metadata.is_file(),
            is_link: metadata.is_symlink(),
        }
    }
}

pub(super) struct Reading {
    pub(super) content: Content,
    pub(super) is_steady: bool,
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

    pub(super) fn read(path: &Path, stamp: Option<Stamp>, budget: &mut Budget) -> Reading {
        let steady = |content| Reading {
            content,
            is_steady: true,
        };
        let Some(stamp) = stamp.filter(|stamp| stamp.is_file || stamp.is_link) else {
            return steady(Self::Absent);
        };
        let identity = format!("{stamp:?}");
        if !budget.open() {
            return steady(Self::unread(identity.as_bytes()));
        }
        let listed = budget.hold(stamp.bytes);
        if !listed && (stamp.is_link || !budget.hold(SNIFFED_BYTES as u64)) {
            return steady(Self::unread(identity.as_bytes()));
        }
        if stamp.is_link {
            return steady(std::fs::read_link(path).map_or(Self::Absent, |target| {
                Self::Text(target.as_os_str().as_bytes().into())
            }));
        }
        let limit = if listed {
            stamp.bytes + 1
        } else {
            SNIFFED_BYTES as u64
        };
        let mut bytes = Vec::new();
        let read = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC)
            .open(path)
            .and_then(|file| {
                (&file).take(limit).read_to_end(&mut bytes)?;
                Ok(Stamp::from(&file.metadata()?))
            });
        let is_steady = read.as_ref().is_ok_and(|after| *after == stamp);
        let content = match read {
            Ok(_) if listed && bytes.len() as u64 == stamp.bytes => Self::of(bytes),
            Ok(_) if is_binary(&bytes) => Self::Binary(blake3::hash(identity.as_bytes())),
            _ => Self::unread(identity.as_bytes()),
        };
        Reading { content, is_steady }
    }

    pub(super) fn retained_bytes(&self) -> usize {
        match self {
            Self::Text(bytes) => bytes.len(),
            _ => 0,
        }
    }
}
