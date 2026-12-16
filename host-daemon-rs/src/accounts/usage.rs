use super::types::{AccountSnapshot, AccountState, Identity, UsageWindow};
use crate::providers::codex::router::Quota;
use anyhow::{Result, ensure};
use serde_json::Value;

const LAST_KNOWN_USAGE_SECONDS: f64 = 1800.0;

pub(crate) fn is_last_known(observed_at: Option<f64>, now: f64) -> bool {
    observed_at.is_some_and(|at| now - at <= LAST_KNOWN_USAGE_SECONDS)
}

pub(crate) fn codex_identity_in_workspace(account: &Value, workspace: &str) -> Option<Identity> {
    let account = account.get("account")?;
    if account["type"] != "chatgpt" {
        return None;
    }
    let email = account["email"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .map(str::to_lowercase);
    let workspace = (!workspace.trim().is_empty()).then(|| workspace.to_owned());
    // Neither an email alone nor a workspace shared by several members proves identity.
    let email_key = email.as_deref()?;
    let workspace_key = workspace.as_deref()?;
    let key = format!(
        "codex:{}",
        crate::ids::sha256_hex(format!("{email_key}\0{workspace_key}"))
    );
    Some(Identity {
        key,
        email,
        workspace,
    })
}

pub(crate) fn apply_codex(
    snapshot: &mut AccountSnapshot,
    account: &Value,
    limits: Option<&Quota>,
) -> Result<()> {
    let authenticated = account["account"]["type"] == "chatgpt";
    snapshot.plan = limits
        .and_then(|quota| {
            quota.rate_limits["rateLimits"]["planType"]
                .as_str()
                .or_else(|| quota.rate_limits["rateLimitsByLimitId"]["codex"]["planType"].as_str())
        })
        .or_else(|| account["account"]["planType"].as_str())
        .map(str::to_owned);
    snapshot.state = if authenticated {
        AccountState::Ready
    } else {
        AccountState::AuthenticationRequired
    };
    snapshot.resets = None;
    snapshot.windows.clear();
    snapshot.stale = limits.is_none();
    if !authenticated {
        snapshot.observed_at = None;
        return Ok(());
    }
    if let Some(limits) = limits {
        snapshot.windows = codex_usage_windows(&limits.rate_limits)?;
        snapshot.observed_at = Some(limits.observed_at);
    }
    Ok(())
}

pub(crate) fn codex_usage_windows(limits: &Value) -> Result<Vec<UsageWindow>> {
    let mut windows = Vec::new();
    if let Some(buckets) = limits["rateLimitsByLimitId"]
        .as_object()
        .filter(|b| !b.is_empty())
    {
        for (key, bucket) in buckets {
            codex_windows(&mut windows, key, bucket)?;
        }
    } else if let Some(bucket) = limits.get("rateLimits") {
        codex_windows(&mut windows, "codex", bucket)?;
    }
    Ok(windows)
}

pub(crate) fn combined_usage(accounts: &[Vec<UsageWindow>]) -> Vec<UsageWindow> {
    let Some((first, others)) = accounts.split_first() else {
        return Vec::new();
    };
    first
        .iter()
        .filter(|window| window.model.is_none())
        .filter_map(|window| {
            let mut combined = window.clone();
            for other in others {
                let same = other.iter().find(|candidate| {
                    candidate.model.is_none()
                        && candidate.duration_minutes == window.duration_minutes
                })?;
                combined.used_percent += same.used_percent;
                combined.resets_at = match (combined.resets_at, same.resets_at) {
                    (Some(first), Some(second)) => Some(first.min(second)),
                    (first, second) => first.or(second),
                };
            }
            if !others.is_empty() {
                combined.used_percent /= accounts.len() as f64;
                combined.label = format!("{} across {} accounts", combined.label, accounts.len());
            }
            Some(combined)
        })
        .collect()
}

pub(crate) fn retain_codex_usage(
    snapshot: &mut AccountSnapshot,
    previous: &AccountSnapshot,
    now: f64,
) {
    if snapshot.identity.is_some()
        && previous.identity == snapshot.identity
        && previous.generation == snapshot.generation
        && is_last_known(previous.observed_at, now)
    {
        if previous.plan.is_some() {
            snapshot.plan = previous.plan.clone();
        }
        snapshot.windows = previous.windows.clone();
        snapshot.resets = previous.resets.clone();
        snapshot.observed_at = previous.observed_at;
    }
}

fn codex_windows(windows: &mut Vec<UsageWindow>, bucket_id: &str, bucket: &Value) -> Result<()> {
    for slot in ["primary", "secondary"] {
        let window = &bucket[slot];
        let Some(percent) = window["usedPercent"].as_f64() else {
            continue;
        };
        ensure!(
            percent.is_finite() && (0.0..=100.0).contains(&percent),
            "Invalid native quota percentage"
        );
        let duration = window["windowDurationMins"].as_i64();
        let label = match duration {
            Some(300) => "Five hours".into(),
            Some(10080) => "Weekly".into(),
            Some(n) => format!("{n} minutes"),
            None => "Reported allowance".into(),
        };
        let label = if bucket_id == "codex" {
            label
        } else {
            format!(
                "{} · {label}",
                bucket["limitName"].as_str().unwrap_or(bucket_id)
            )
        };
        windows.push(UsageWindow {
            id: format!("{bucket_id}:{slot}"),
            label,
            duration_minutes: duration,
            used_percent: percent,
            resets_at: window["resetsAt"].as_f64(),
            model: if bucket_id == "codex" {
                None
            } else {
                Some(bucket_id.to_owned())
            },
            observed_at: None,
        });
    }
    Ok(())
}

pub(crate) fn apply_claude(snapshot: &mut AccountSnapshot, status: &Value) -> Result<()> {
    snapshot.identity = None;
    snapshot.plan = None;
    snapshot.active_turns = status["activeTurns"].as_u64().unwrap_or(0) as usize;
    snapshot.state = if status["ok"] == true {
        AccountState::Ready
    } else {
        AccountState::Unavailable
    };
    snapshot.windows.clear();
    snapshot.resets = None;
    snapshot.observed_at = None;
    snapshot.stale = true;
    snapshot.error = if snapshot.state == AccountState::Ready {
        None
    } else {
        status["error"].as_str().map(str::to_owned)
    };
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn claude_readiness_carries_the_router_error_without_usage() {
        let mut snapshot = AccountSnapshot::pending(&super::super::types::Enrollment {
            id: "e1741c43-3d9a-4448-9f4a-3c7e5906e852"
                .to_owned()
                .try_into()
                .unwrap(),
            provider: crate::providers::Provider::Claude,
            label: "Claude".into(),
            enabled: true,
            generation: 1,
            identity: None,
            voice_account_id: None,
            router_account_id: None,
        });
        let error = "RC_CODEX_GATEWAY_ROUTER_KEY_FILE must be one llm-router key in a regular file owned by the gateway user with mode 0600";
        apply_claude(
            &mut snapshot,
            &json!({"ok":false,"error":error,"activeTurns":0}),
        )
        .unwrap();
        assert_eq!(snapshot.state, AccountState::Unavailable);
        assert_eq!(snapshot.error.as_deref(), Some(error));
        assert!(snapshot.windows.is_empty());
        assert!(snapshot.observed_at.is_none());
        apply_claude(
            &mut snapshot,
            &json!({"ok":true,"error":null,"activeTurns":0}),
        )
        .unwrap();
        assert_eq!(snapshot.state, AccountState::Ready);
        assert!(snapshot.error.is_none());
    }

    #[test]
    fn a_failed_quota_read_keeps_only_the_same_verified_accounts_recent_usage() {
        let entry = super::super::types::Enrollment::unbound(
            "e1741c43-3d9a-4448-9f4a-3c7e5906e852"
                .to_owned()
                .try_into()
                .unwrap(),
            "A",
        );
        let account =
            json!({"account":{"type":"chatgpt","email":"a@example.test","planType":"pro"}});
        let mut previous = AccountSnapshot::pending(&entry);
        apply_codex(
            &mut previous,
            &account,
            Some(&Quota {rate_limits: json!({"accountId":"workspace-a","rateLimits":{"planType":"prolite","primary":{"usedPercent":66,"windowDurationMins":10080}}}), observed_at: 1700000000.0, resets:None}),
        )
        .unwrap();
        previous.identity = codex_identity_in_workspace(&account, "workspace-a");
        assert_eq!(previous.plan.as_deref(), Some("prolite"));
        assert_eq!(previous.observed_at, Some(1700000000.0));
        let observed = previous.observed_at.unwrap();
        let failed_read = |workspace: &str, generation: u64, now: f64| {
            let mut sample = AccountSnapshot::pending(&entry);
            sample.generation = generation;
            apply_codex(&mut sample, &account, None).unwrap();
            sample.identity = codex_identity_in_workspace(&account, workspace);
            retain_codex_usage(&mut sample, &previous, now);
            sample
        };

        let recent = failed_read("workspace-a", 1, observed + 60.0);
        assert!(recent.stale);
        assert_eq!(recent.observed_at, Some(observed));
        assert_eq!(recent.windows.len(), 1);
        assert_eq!(recent.windows[0].used_percent, 66.0);

        for sample in [
            failed_read("workspace-a", 1, observed + LAST_KNOWN_USAGE_SECONDS + 1.0),
            failed_read("workspace-b", 1, observed + 60.0),
            failed_read("workspace-a", 2, observed + 60.0),
        ] {
            assert!(sample.windows.is_empty());
            assert!(sample.observed_at.is_none());
        }
    }

    #[test]
    fn combined_usage_averages_only_general_windows_every_account_reports() {
        let window =
            |minutes: i64, used_percent: f64, resets_at: f64, model: Option<&str>| UsageWindow {
                id: "window".into(),
                label: "Weekly".into(),
                duration_minutes: Some(minutes),
                used_percent,
                resets_at: Some(resets_at),
                model: model.map(str::to_owned),
                observed_at: None,
            };
        let first = vec![
            window(10080, 100.0, 900.0, None),
            window(300, 50.0, 100.0, None),
            window(10080, 90.0, 900.0, Some("spark")),
        ];
        let second = vec![window(10080, 20.0, 400.0, None)];

        let combined = combined_usage(&[first.clone(), second]);
        assert_eq!(combined.len(), 1);
        assert_eq!(combined[0].used_percent, 60.0);
        assert_eq!(combined[0].resets_at, Some(400.0));
        assert_eq!(combined[0].label, "Weekly across 2 accounts");

        let alone = combined_usage(&[first]);
        assert_eq!(alone.len(), 2);
        assert_eq!(alone[0].label, "Weekly");
        assert_eq!(alone[0].used_percent, 100.0);
    }

    #[test]
    fn codex_quota_duration_not_slot_defines_label() {
        let mut windows = Vec::new();
        codex_windows(
            &mut windows,
            "codex",
            &json!({"primary":{"usedPercent":78,"windowDurationMins":10080},"secondary":null}),
        )
        .unwrap();
        assert_eq!(windows.len(), 1);
        assert_eq!(windows[0].label, "Weekly");
        assert!(windows[0].resets_at.is_none());
    }
    #[test]
    fn codex_identity_needs_email_and_workspace_and_never_api_auth() {
        let a = json!({"account":{"type":"chatgpt","email":"a@example.test"}});
        let b = json!({"account":{"type":"chatgpt","email":"b@example.test"}});
        assert_ne!(
            codex_identity_in_workspace(&a, "shared-workspace")
                .unwrap()
                .key,
            codex_identity_in_workspace(&b, "shared-workspace")
                .unwrap()
                .key
        );
        assert!(codex_identity_in_workspace(&a, "").is_none());
        assert!(
            codex_identity_in_workspace(&json!({"account":{"type":"apiKey"}}), "shared-workspace")
                .is_none()
        );
    }
}
