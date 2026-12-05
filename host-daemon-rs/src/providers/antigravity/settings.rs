use std::path::{Path, PathBuf};

use anyhow::{Context, Result, ensure};
use tracing::warn;

use crate::config::{ConfigSources, HostPaths};

const NATIVE_STORES: &str = "remotecoder";

#[derive(Debug, Clone)]
pub(crate) struct AntigravitySettings {
    pub(crate) binary: PathBuf,
    pub(crate) native_home: PathBuf,
    pub(crate) profile_dir: PathBuf,
    pub(crate) mcp_endpoint: String,
    pub(crate) state_dir: PathBuf,
}

impl AntigravitySettings {
    pub(crate) fn load(
        sources: &ConfigSources,
        paths: &HostPaths,
        gateway_port: u16,
    ) -> Result<Option<Self>> {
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
        let user = nix::unistd::User::from_uid(nix::unistd::getuid())
            .context("reading the OS account for Antigravity's native sign-in")?
            .context("the OS account has no passwd entry")?;
        ensure!(
            user.dir.is_absolute(),
            "Antigravity's OS account home must be absolute"
        );
        Ok(Some(Self {
            binary,
            profile_dir: paths.home().join(".gemini"),
            mcp_endpoint: format!("http://127.0.0.1:{gateway_port}/mcp"),
            native_home: user.dir,
            state_dir,
        }))
    }

    pub(crate) fn threads_dir(&self) -> PathBuf {
        self.state_dir.join("threads")
    }

    pub(crate) fn discovery_session_path(&self) -> PathBuf {
        self.state_dir.join("discovery-session")
    }

    pub(crate) fn thread_store(thread_id: &str) -> PathBuf {
        Path::new(NATIVE_STORES).join(thread_id)
    }

    pub(crate) fn discovery_store() -> PathBuf {
        Path::new(NATIVE_STORES).join("discovery")
    }

    #[cfg(test)]
    pub(crate) fn for_test(binary: &Path, root: &Path) -> Self {
        Self {
            binary: binary.to_path_buf(),
            native_home: root.to_path_buf(),
            profile_dir: root.join(".gemini"),
            mcp_endpoint: "http://127.0.0.1:8787/mcp".into(),
            state_dir: root.to_path_buf(),
        }
    }
}
