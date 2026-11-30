use std::path::{Path, PathBuf};

use anyhow::{Context, Result, ensure};
use tracing::warn;

use crate::config::{ConfigSources, HostPaths};

#[derive(Debug, Clone)]
pub(crate) struct AntigravitySettings {
    pub(crate) binary: PathBuf,
    pub(crate) native_home: PathBuf,
    pub(crate) profile_dir: PathBuf,
    pub(crate) state_dir: PathBuf,
}

impl AntigravitySettings {
    pub(crate) fn load(sources: &ConfigSources, paths: &HostPaths) -> Result<Option<Self>> {
        let Some(binary) = sources.optional_string("RC_ANTIGRAVITY_BIN") else {
            return Ok(None);
        };
        let binary = PathBuf::from(binary);
        ensure!(
            binary.is_absolute(),
            "RC_ANTIGRAVITY_BIN must be an absolute path to Google's agy executable"
        );
        if !binary.is_file() {
            warn!(
                path = %binary.display(),
                "Antigravity executable is missing; Antigravity turns fail until it is installed"
            );
        }
        let state_dir = paths.state("antigravity");
        Ok(Some(Self {
            binary,
            native_home: account_home()?,
            profile_dir: state_dir.join("gemini"),
            state_dir,
        }))
    }

    pub(crate) fn threads_dir(&self) -> PathBuf {
        self.state_dir.join("threads")
    }

    pub(crate) fn discovery_session_path(&self) -> PathBuf {
        self.state_dir.join("discovery-session")
    }

    pub(crate) fn scratch_dir(&self) -> PathBuf {
        self.state_dir.join("scratch")
    }

    #[cfg(test)]
    pub(crate) fn for_test(binary: &Path, root: &Path) -> Self {
        Self {
            binary: binary.to_path_buf(),
            native_home: root.join("home"),
            profile_dir: root.join("gemini"),
            state_dir: root.to_path_buf(),
        }
    }
}

fn account_home() -> Result<PathBuf> {
    let user = nix::unistd::User::from_uid(nix::unistd::getuid())
        .context("reading the OS account for Antigravity's native sign-in")?
        .context("the OS account has no passwd entry")?;
    ensure!(
        Path::new(&user.dir).is_absolute(),
        "the OS account's home directory is not absolute"
    );
    Ok(user.dir)
}
