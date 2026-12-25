use std::time::Duration;

use tokio::sync::Mutex;
use tokio::time::Instant;

const OUTAGE_RECHECK: Duration = Duration::from_secs(15);
const RELEASE_SPACING: Duration = Duration::from_secs(2);

pub(super) struct RetryRelease {
    next: Mutex<Instant>,
}

impl Default for RetryRelease {
    fn default() -> Self {
        Self {
            next: Mutex::new(Instant::now()),
        }
    }
}

impl RetryRelease {
    pub(super) async fn admit(&self, reachable: impl Future<Output = bool>) -> bool {
        let Ok(mut next) = self.next.try_lock() else {
            return false;
        };
        if Instant::now() < *next {
            return false;
        }
        let reachable = reachable.await;
        *next = Instant::now()
            + if reachable {
                RELEASE_SPACING
            } else {
                OUTAGE_RECHECK
            };
        reachable
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn retries_wait_out_an_outage_and_then_leave_one_at_a_time() {
        let release = RetryRelease::default();
        assert!(!release.admit(async { false }).await);
        assert!(!release.admit(async { panic!("probed too soon") }).await);
        tokio::time::advance(OUTAGE_RECHECK).await;
        assert!(!release.admit(async { false }).await);
        tokio::time::advance(OUTAGE_RECHECK).await;
        assert!(release.admit(async { true }).await);
        assert!(!release.admit(async { panic!("released together") }).await);
        tokio::time::advance(RELEASE_SPACING).await;
        assert!(release.admit(async { true }).await);
    }
}
