use std::fs;
use std::io::{self, Read};
use std::path::Path;

use anyhow::{Context, Result, ensure};

use crate::storage::private_state::{self, Creation};

use super::AntigravitySettings;
use super::store::Store;

pub(super) fn split_thread_stores(settings: &AntigravitySettings, store: &Store) -> Result<()> {
    let receipt = settings.state_dir.join("thread-stores-migrated");
    if receipt.is_file() {
        return Ok(());
    }
    let shared = settings.profile_dir.join("antigravity-cli");
    for (thread_id, session) in store.sessions()? {
        let target = settings
            .profile_dir
            .join(AntigravitySettings::thread_store(&thread_id));
        for entry in [
            format!("brain/{session}"),
            format!("annotations/{session}.pbtxt"),
            format!("conversations/{session}.db-wal"),
            format!("conversations/{session}.db"),
        ] {
            copy_missing(&shared.join(&entry), &target.join(&entry)).with_context(|| {
                format!("copying Gemini thread {thread_id}'s {entry} into its own store")
            })?;
        }
    }
    private_state::replace(&receipt, b"1\n")
}

pub(super) fn migrate(settings: &AntigravitySettings) -> Result<()> {
    let legacy = settings.state_dir.join("gemini/antigravity-cli");
    let native = settings.profile_dir.join("antigravity-cli");
    let receipt = settings.state_dir.join("native-profile-migrated");
    if !legacy.is_dir() || receipt.is_file() {
        return Ok(());
    }

    for directory in ["brain", "implicit", "annotations", "conversations"] {
        copy_missing(&legacy.join(directory), &native.join(directory)).with_context(|| {
            format!("migrating Antigravity's {directory} to the native profile")
        })?;
    }
    crate::storage::private_state::replace(&receipt, b"1\n")
}

fn copy_missing(source: &Path, target: &Path) -> Result<()> {
    let metadata = match fs::symlink_metadata(source) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    if metadata.is_dir() {
        fs::create_dir_all(target)?;
        ensure!(
            fs::symlink_metadata(target)?.is_dir(),
            "native profile directory conflicts at {}",
            target.display()
        );
        for entry in fs::read_dir(source)? {
            let entry = entry?;
            copy_missing(&entry.path(), &target.join(entry.file_name()))?;
        }
    } else {
        ensure!(
            metadata.is_file(),
            "unsupported legacy entry {}",
            source.display()
        );
        let created = private_state::create_new_with(target, |output| {
            io::copy(&mut fs::File::open(source)?, output)?;
            Ok(())
        })?;
        if created == Creation::AlreadyExists {
            ensure!(
                fs::symlink_metadata(target)?.is_file() && equal_files(source, target)?,
                "native profile file conflicts at {}",
                target.display()
            );
        }
    }
    Ok(())
}

fn equal_files(source: &Path, target: &Path) -> io::Result<bool> {
    let mut source = fs::File::open(source)?;
    let mut target = fs::File::open(target)?;
    let mut remaining = source.metadata()?.len();
    if remaining != target.metadata()?.len() {
        return Ok(false);
    }
    let mut source_bytes = [0; 8192];
    let mut target_bytes = [0; 8192];
    while remaining > 0 {
        let count = remaining.min(source_bytes.len() as u64) as usize;
        source.read_exact(&mut source_bytes[..count])?;
        target.read_exact(&mut target_bytes[..count])?;
        if source_bytes[..count] != target_bytes[..count] {
            return Ok(false);
        }
        remaining -= count as u64;
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::super::store::ThreadRecord;
    use super::*;

    #[test]
    fn each_thread_session_is_copied_into_its_own_store_once() {
        let root = tempfile::tempdir().unwrap();
        let settings = AntigravitySettings::for_test(Path::new("/usr/bin/false"), root.path());
        let store = Store::open(settings.threads_dir(), 0).unwrap();
        let thread = super::super::new_thread_id();
        let mut record = ThreadRecord::new(thread.clone(), "m".into(), "e".into(), "/".into(), 0);
        record.session_id = Some("s1".into());
        store.save(record).unwrap();
        let shared = settings.profile_dir.join("antigravity-cli");
        let transcript = "brain/s1/.system_generated/logs/transcript_full.jsonl";
        fs::create_dir_all(shared.join("conversations")).unwrap();
        fs::create_dir_all(shared.join(transcript).parent().unwrap()).unwrap();
        fs::write(shared.join("conversations/s1.db"), b"db").unwrap();
        fs::write(shared.join("conversations/s1.db-wal"), b"wal").unwrap();
        fs::write(shared.join("conversations/other.db"), b"other").unwrap();
        fs::write(shared.join(transcript), b"{}").unwrap();
        let own = settings
            .profile_dir
            .join(AntigravitySettings::thread_store(&thread));
        let receipt = settings.state_dir.join("thread-stores-migrated");
        fs::create_dir_all(own.join("conversations")).unwrap();
        fs::write(own.join("conversations/s1.db"), b"conflict").unwrap();

        let error = split_thread_stores(&settings, &store).unwrap_err();
        assert!(format!("{error:#}").contains("file conflicts"));
        assert!(!receipt.exists());

        fs::remove_file(own.join("conversations/s1.db")).unwrap();
        split_thread_stores(&settings, &store).unwrap();
        assert!(receipt.is_file());
        assert_eq!(fs::read(own.join("conversations/s1.db")).unwrap(), b"db");
        assert_eq!(
            fs::read(own.join("conversations/s1.db-wal")).unwrap(),
            b"wal"
        );
        assert_eq!(fs::read(own.join(transcript)).unwrap(), b"{}");
        assert!(!own.join("conversations/other.db").exists());

        fs::write(own.join("conversations/s1.db"), b"newer turns").unwrap();
        split_thread_stores(&settings, &store).unwrap();
        assert_eq!(
            fs::read(own.join("conversations/s1.db")).unwrap(),
            b"newer turns"
        );
    }

    #[test]
    fn conflicting_migration_has_no_receipt_and_identical_files_allow_retry() {
        let root = tempfile::tempdir().unwrap();
        let settings = AntigravitySettings::for_test(Path::new("/usr/bin/false"), root.path());
        let legacy = settings
            .state_dir
            .join("gemini/antigravity-cli/conversations");
        let native = settings.profile_dir.join("antigravity-cli/conversations");
        fs::create_dir_all(&legacy).unwrap();
        fs::create_dir_all(&native).unwrap();
        fs::write(legacy.join("session.db"), b"legacy").unwrap();
        fs::write(native.join("session.db"), b"native").unwrap();
        let receipt = settings.state_dir.join("native-profile-migrated");
        let error = migrate(&settings).unwrap_err();
        assert!(format!("{error:#}").contains("native profile file conflicts"));
        assert!(!receipt.exists());
        assert_eq!(fs::read(native.join("session.db")).unwrap(), b"native");
        fs::write(native.join("session.db"), b"legacy").unwrap();
        migrate(&settings).unwrap();
        assert!(receipt.is_file());
    }
}
