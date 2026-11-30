use std::fs;
use std::io;
use std::path::Path;

use anyhow::{Context, Result};

use super::AntigravitySettings;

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
        for entry in fs::read_dir(source)? {
            let entry = entry?;
            copy_missing(&entry.path(), &target.join(entry.file_name()))?;
        }
    } else if metadata.is_file() && !target.exists() {
        crate::storage::private_state::create_new_with(target, |output| {
            io::copy(&mut fs::File::open(source)?, output)?;
            Ok(())
        })?;
    }
    Ok(())
}
