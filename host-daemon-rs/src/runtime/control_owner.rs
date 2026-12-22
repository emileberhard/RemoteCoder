use super::recovery::RecoveryStore;
use anyhow::{Context, Result};
use std::fs::File;
use std::time::Duration;

pub(crate) struct ControlOwnerLease {
    file: File,
}

impl Drop for ControlOwnerLease {
    fn drop(&mut self) {
        let _ = self.file.unlock();
    }
}

impl ControlOwnerLease {
    pub(crate) fn acquire(store: &RecoveryStore) -> Result<Self> {
        Self::try_acquire(store)?.context("another gateway owns Codex recovery control; wait for that process to exit before restoring ingress")
    }

    fn try_acquire(store: &RecoveryStore) -> Result<Option<Self>> {
        let path = store.path().with_extension("control.lock");
        let parent = path.parent().context("control owner lock has no parent")?;
        crate::storage::private_state::ensure_private_directory(parent)?;
        let file = crate::storage::lock_file::open(&path)
            .with_context(|| format!("opening control owner lock {}", path.display()))?;
        match file.try_lock() {
            Ok(()) => Ok(Some(Self { file })),
            Err(std::fs::TryLockError::WouldBlock) => Ok(None),
            Err(std::fs::TryLockError::Error(error)) => {
                Err(error).with_context(|| format!("locking control owner {}", path.display()))
            }
        }
    }
}

pub(super) async fn wait_for_control_owner_exit(
    store: &RecoveryStore,
    timeout: Duration,
) -> Result<()> {
    let deadline = tokio::time::Instant::now() + timeout;
    loop {
        if let Some(_owner) = ControlOwnerLease::try_acquire(store)? {
            return Ok(());
        }
        if tokio::time::Instant::now() >= deadline {
            anyhow::bail!(
                "timed out waiting for Codex recovery control owner to exit; ingress remains fenced, retry after that gateway process exits"
            );
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn replacement_waits_for_lease_release_and_times_out_while_owner_lives() {
        let root = tempfile::tempdir().expect("isolated control state");
        let store = RecoveryStore::new(root.path().join("state/recovery.json"));
        let owner = ControlOwnerLease::acquire(&store).expect("first control owner");
        let failure = wait_for_control_owner_exit(&store, Duration::from_millis(250))
            .await
            .expect_err("a live owner must prevent replacement");
        assert!(failure.to_string().contains("ingress remains fenced"));
        drop(owner);
        wait_for_control_owner_exit(&store, Duration::from_millis(250))
            .await
            .expect("the released lease allows replacement");
        let _replacement = ControlOwnerLease::acquire(&store).expect("replacement owns control");
    }
}
