use super::input_writer::InputSlot;
use super::{
    ClaudeRuntime, ClaudeSupervisor, IdleEligibility, IdlePolicy, InputWriter, ProcessAdmission,
    RuntimeTurn, TurnControlError, TurnErrorData, TurnOrigin, TurnPhase, TurnStartError,
    WakeEvidence, annotate_agent_initiated, lifecycle,
};
use crate::ids::new_session_uuid;
use crate::providers::InputActivity;
use crate::providers::claude::translate::TurnTranslator;
use crate::providers::claude::{
    ClaudeSelection, ClaudeTurnRequest, ClaudeUserInput, claude_thread_id,
};
use crate::rpc::error::RpcCode;
use nix::unistd::Pid;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::MutexGuard;
use tokio_util::task::task_tracker::TaskTrackerToken;
use tracing::{debug, info, warn};

fn account_replacement_ready(
    runtime: Option<&ClaudeRuntime>,
    group: i32,
    evidence: WakeEvidence,
) -> Result<&ClaudeRuntime, TurnStartError> {
    let runtime = runtime
        .filter(|runtime| runtime.process_group_id == group)
        .ok_or_else(|| TurnStartError {
            data: None,
            code: RpcCode::ServerBusy,
            message: "Claude runtime changed while checking scheduled work; retry".into(),
        })?;
    if matches!(evidence, WakeEvidence::Unreadable)
        || matches!(
            IdlePolicy::eligibility(runtime, evidence, tokio::time::Instant::now()),
            IdleEligibility::Busy
        )
    {
        return Err(TurnStartError { data: None, code: RpcCode::ServerBusy, message: "Claude has active work or scheduled work could not be checked; retry when it finishes or its transcript is readable".into() });
    }
    Ok(runtime)
}

fn compaction_conflict() -> TurnStartError {
    TurnStartError {
        data: None,
        code: RpcCode::Conflict,
        message: "Claude has moved on from the turn that requested compaction".into(),
    }
}

impl ClaudeSupervisor {
    /// Starts a turn and returns its id once the prompt reaches Claude's stdin.
    ///
    /// A second turn on a busy thread is rejected rather than queued: a silently
    /// queued turn looks identical to a hung one from the phone. `steer` is the
    /// explicit path for adding guidance to the active turn.
    pub(crate) async fn start_turn(
        self: &Arc<Self>,
        request: ClaudeTurnRequest,
    ) -> Result<String, TurnStartError> {
        let _start_guard = self.lifecycles.lock(&request.thread_id).await;
        self.start_turn_locked(request, TurnOrigin::Dispatched)
            .await
    }

    /// A local CLI command must never fold into an agent-initiated response.
    pub(crate) async fn start_compaction(
        self: &Arc<Self>,
        mut request: ClaudeTurnRequest,
        after_turn: Option<&str>,
    ) -> Result<String, TurnStartError> {
        let _guard = self.lifecycles.lock(&request.thread_id).await;
        self.wait_for_finishing_turn(&request.thread_id).await;
        let reservation = self.reserve_start(&request).await?;
        if let Some(after_turn) = after_turn
            && !self
                .runtimes
                .lock()
                .await
                .get(&request.thread_id)
                .is_some_and(|runtime| {
                    runtime.authorized_compaction_after.as_deref() == Some(after_turn)
                })
        {
            return Err(compaction_conflict());
        }
        if let Some((selection, _, account)) = self.recorded_selection(&request.thread_id).await? {
            request.selection = selection;
            request.claude_account = account;
        }
        drop(reservation);
        let origin = after_turn.map_or(TurnOrigin::Dispatched, |after_turn| {
            TurnOrigin::Compaction { after_turn }
        });
        self.start_turn_locked(request, origin).await
    }

    pub(crate) async fn start_turn_with_recorded_selection(
        self: &Arc<Self>,
        mut request: ClaudeTurnRequest,
    ) -> Result<String, TurnStartError> {
        let _start_guard = self.lifecycles.lock(&request.thread_id).await;
        self.refuse_while_user_turn_runs(&request).await?;
        if let Some((selection, _, _)) = self.recorded_selection(&request.thread_id).await? {
            request.selection = selection;
        }
        self.start_turn_locked(request, TurnOrigin::Dispatched)
            .await
    }

    async fn refuse_while_user_turn_runs(
        &self,
        request: &ClaudeTurnRequest,
    ) -> Result<(), TurnStartError> {
        self.wait_for_finishing_turn(&request.thread_id).await;
        if self
            .runtimes
            .lock()
            .await
            .get(&request.thread_id)
            .is_some_and(|runtime| {
                runtime
                    .running_turn()
                    .is_some_and(|turn| !turn.agent_initiated)
            })
        {
            self.reserve_start(request).await?;
        }
        Ok(())
    }

    pub(super) async fn recorded_selection(
        &self,
        thread_id: &str,
    ) -> Result<Option<(ClaudeSelection, String, Option<String>)>, TurnStartError> {
        let parent = self
            .conversation_index
            .parent(thread_id)
            .await
            .map_err(|error| TurnStartError {
                data: None,
                code: RpcCode::Unavailable,
                message: format!("Claude selection could not be read: {error:#}"),
            })?;
        if let Some(selection) = parent.selection {
            let cwd = selection.cwd.clone();
            let account = selection.claude_account.clone();
            return Ok(Some((selection.selection(), cwd, account)));
        }
        let runtime = self
            .runtimes
            .lock()
            .await
            .get(thread_id)
            .map(|runtime| (runtime.cwd.clone(), runtime.claude_account.clone()));
        let Some((cwd, account)) = runtime else {
            return Ok(None);
        };
        let selection = self
            .observed_runtime_settings(thread_id)
            .await
            .map_err(TurnStartError::unresponsive)?;
        Ok(selection.map(|selection| (selection, cwd, account)))
    }

    pub(super) async fn start_turn_locked(
        self: &Arc<Self>,
        request: ClaudeTurnRequest,
        origin: TurnOrigin<'_>,
    ) -> Result<String, TurnStartError> {
        let policy = self.conversation_launch_policy(&request.thread_id).await?;
        self.start_turn_with_policy(request, origin, policy).await
    }

    pub(super) async fn start_turn_with_policy(
        self: &Arc<Self>,
        mut request: ClaudeTurnRequest,
        origin: TurnOrigin<'_>,
        policy: super::jobs::LaunchPolicy,
    ) -> Result<String, TurnStartError> {
        self.refuse_while_closing()?;
        if matches!(origin, TurnOrigin::Compaction { .. }) && policy.job().is_some() {
            return Err(compaction_conflict());
        }
        let route = self
            .validate_route(
                &request.thread_id,
                &request.selection,
                request.claude_account.as_deref(),
                request.first_turn,
            )
            .await?;
        self.recover_stored_cwd(&mut request, &policy).await?;
        request.input.client_id.get_or_insert_with(new_session_uuid);
        self.prepare_job_resume(&request, &policy).await?;
        let mut prepared = super::input_writer::InputWriter::prepare_input(&request.input)
            .map_err(TurnStartError::from)?;
        let stop_generation = self
            .stop_generation(&request.thread_id)
            .await
            .map_err(|error| TurnStartError {
                data: None,
                code: RpcCode::Internal,
                message: format!("the Stop state could not be read: {error:#}"),
            })?;
        self.check_callback_generation(&request.thread_id, origin)
            .await?;
        self.refuse_while_user_turn_runs(&request).await?;
        let account_group = self
            .runtimes
            .lock()
            .await
            .get(&request.thread_id)
            .filter(|runtime| runtime.claude_account != request.claude_account)
            .map(|runtime| runtime.process_group_id);
        let mut early_admission = None;
        let mut prepared_runtime = None;
        let retired_account = if let Some(group) = account_group {
            let evidence = self.refresh_wakes(&request.thread_id, group).await;
            {
                let runtimes = self.runtimes.lock().await;
                account_replacement_ready(runtimes.get(&request.thread_id), group, evidence)?;
            }
            early_admission = Some(self.reserve_start(&request).await?);
            if self.settings.claude_path.is_absolute() {
                crate::providers::claude::auth::validate_claude_path(&self.settings.claude_path)
                    .map_err(|error| {
                        TurnStartError::internal(format!(
                            "Claude executable is unavailable: {error:#}"
                        ))
                    })?;
            }
            prepared_runtime = Some(self.prepare_runtime(&request, &policy, &route).await?);
            self.check_callback_generation(&request.thread_id, origin)
                .await?;
            let mut runtimes = self.runtimes.lock().await;
            self.refuse_while_closing()?;
            let runtime =
                account_replacement_ready(runtimes.get(&request.thread_id), group, evidence)?;
            let now = tokio::time::Instant::now();
            for wake in runtime.wakes.scheduled(now, SystemTime::now()) {
                if let crate::providers::claude::wake_hold::ScheduledWork::Loop { next_wake } = wake
                {
                    let at = next_wake
                        .and_then(|wake| wake.duration_since(UNIX_EPOCH).ok())
                        .and_then(|duration| u64::try_from(duration.as_millis()).ok());
                    request
                        .input
                        .append_note(&crate::providers::claude::restart::loop_ended_notice(at));
                }
            }
            prepared = super::input_writer::InputWriter::prepare_input(&request.input)
                .map_err(TurnStartError::from)?;
            runtimes.remove(&request.thread_id);
            Some(group)
        } else {
            None
        };
        if let Some(group) = retired_account {
            self.journal.runtime(
                "retire",
                serde_json::json!({
                    "reason": "account preference changed", "threadId": request.thread_id,
                    "pid": group, "claudeAccount": request.claude_account,
                    "model": request.selection.model, "effort": request.selection.effort,
                    "fast": request.selection.fast, "cwd": request.cwd,
                }),
            );
            self.terminate_group(Pid::from_raw(group)).await;
        }
        let update_warm_runtime = self
            .runtimes
            .lock()
            .await
            .get(&request.thread_id)
            .is_some_and(|runtime| {
                runtime.hosts(&policy)
                    && runtime.session_uuid == request.session_uuid
                    && runtime.cwd == request.cwd
                    && !runtime
                        .settings
                        .as_ref()
                        .is_some_and(|settings| settings.accepts(&request))
            });
        if update_warm_runtime
            && let Err(message) = self
                .apply_runtime_settings(&request.thread_id, &request.selection)
                .await
        {
            if matches!(message.data, Some(TurnErrorData::Capacity(_))) {
                return Err(message);
            }
            let idle = self
                .runtimes
                .lock()
                .await
                .get(&request.thread_id)
                .is_some_and(ClaudeRuntime::is_idle);
            if !idle {
                return Err(match message.data {
                    Some(TurnErrorData::DeliveryUncertain) => {
                        TurnStartError::unresponsive(message.message)
                    }
                    _ => message,
                });
            }
            warn!(%message, thread_id = %request.thread_id, "retiring idle Claude runtime after an unconfirmed settings change");
            if let Some(runtime) = self.runtimes.lock().await.get_mut(&request.thread_id) {
                runtime.settings = None;
            }
        }
        if request.input.text != "/compact" && !matches!(origin, TurnOrigin::Queued) {
            let folded = self
                .fold_into_agent_initiated_turn(&request, &prepared, origin, &policy)
                .await;
            if matches!(&folded, Ok(Some(_)))
                || matches!(&folded, Err(error) if error.is_queued_stall())
            {
                self.remember_parent(&request, origin, stop_generation)
                    .await;
            }
            if let Some(turn_id) = folded? {
                return Ok(turn_id);
            }
        }
        let _admission = match early_admission {
            Some(admission) => admission,
            None => self.reserve_start(&request).await?,
        };

        let (turn_id, mut translator) = self.new_turn(&request.thread_id, &request.cwd);
        if request.input.text == "/compact" {
            translator.expect_manual_compaction();
        }
        let agent_initiated = matches!(origin, TurnOrigin::Callback { .. });
        translator.set_turn_selection(&request.selection);
        let mut started_notification = translator.turn_started();
        if agent_initiated {
            annotate_agent_initiated(&mut started_notification, None);
        }

        let stale_group = {
            let mut runtimes = self.runtimes.lock().await;
            self.refuse_while_closing()?;
            match runtimes.get(&request.thread_id) {
                Some(runtime) if runtime.matches(&request) && runtime.hosts(&policy) => None,
                _ if matches!(origin, TurnOrigin::Compaction { .. }) => {
                    return Err(compaction_conflict());
                }
                Some(runtime) if runtime.activity() != InputActivity::Idle => {
                    return Err(TurnStartError {
                        data: None,
                        code: RpcCode::ServerBusy,
                        message: "Claude is still working and cannot change configuration".into(),
                    });
                }
                Some(runtime) => {
                    let group = runtime.process_group_id;
                    runtimes.remove(&request.thread_id);
                    Some(group)
                }
                None => None,
            }
        };
        if let Some(group) = stale_group {
            self.journal.runtime(
                "retire",
                serde_json::json!({
                    "reason": "configuration changed",
                    "threadId": request.thread_id,
                    "claudeAccount": request.claude_account,
                    "pid": group,
                    "model": request.selection.model,
                    "effort": request.selection.effort,
                    "fast": request.selection.fast,
                    "cwd": request.cwd,
                }),
            );
            self.terminate_group(Pid::from_raw(group)).await;
        }

        let warm = self
            .reserve_warm_input(&request.thread_id, "turn/start")
            .await?;
        self.check_callback_generation(&request.thread_id, origin)
            .await?;
        let (admitted, slot, process_group_id, mut process_admission, adopted) = {
            let mut runtimes = self.runtimes.lock().await;
            let admitted = self.admit_input(&runtimes)?;
            if let TurnOrigin::Compaction { after_turn } = origin
                && !runtimes.get(&request.thread_id).is_some_and(|runtime| {
                    runtime.authorized_compaction_after.as_deref() == Some(after_turn)
                })
            {
                return Err(compaction_conflict());
            }
            if let Some(runtime) = runtimes.get_mut(&request.thread_id) {
                let Some((group, slot)) =
                    warm.filter(|(group, _)| *group == runtime.process_group_id)
                else {
                    return Err(TurnStartError::internal(
                        "the Claude runtime changed while this turn was starting; send it again",
                    ));
                };
                if let Some(active) = &runtime.active_turn {
                    return Err(busy(&request.thread_id, active));
                }
                let adopted = (runtime.launch != policy)
                    .then(|| (runtime.process_identity, runtime.session_uuid.clone()));
                runtime.launch = policy.clone();
                runtime.authorized_compaction_after = None;
                runtime.idle = None;
                runtime.lifecycle_generation = runtime.lifecycle_generation.wrapping_add(1);
                runtime.active_turn = Some(RuntimeTurn::new(
                    translator,
                    agent_initiated,
                    request.input.client_id.clone(),
                ));
                (
                    admitted,
                    slot,
                    group,
                    ProcessAdmission::new(group, Arc::clone(&self.process_registry)),
                    adopted,
                )
            } else {
                drop(runtimes);
                let runtime = match prepared_runtime {
                    Some(runtime) => runtime,
                    None => {
                        let runtime = self.prepare_runtime(&request, &policy, &route).await?;
                        self.check_callback_generation(&request.thread_id, origin)
                            .await?;
                        runtime
                    }
                };
                let spawned = self.spawn_runtime(&request, &policy, runtime)?;
                let slot = spawned.runtime.input.reserve().await?;
                let process_admission = spawned.admission;
                let process_group_id = spawned.process_group_id;
                let stdout = spawned.stdout;
                let stderr = spawned.stderr;

                let mut runtime = spawned.runtime;
                self.record_job_process(&policy, runtime.process_identity, &runtime.session_uuid)
                    .await?;
                runtime.active_turn = Some(RuntimeTurn::new(
                    translator,
                    agent_initiated,
                    request.input.client_id.clone(),
                ));
                self.runtimes
                    .lock()
                    .await
                    .insert(request.thread_id.clone(), runtime);
                self.journal.runtime(
                    "spawn",
                    serde_json::json!({
                        "threadId": request.thread_id,
                        "claudeAccount": request.claude_account,
                        "pid": process_group_id,
                        "model": request.selection.model,
                        "effort": request.selection.effort,
                        "fast": request.selection.fast,
                        "cwd": request.cwd,
                        "sessionUuid": request.session_uuid,
                    }),
                );
                self.start_runtime_tasks(
                    request.thread_id.clone(),
                    process_group_id,
                    stdout,
                    stderr,
                );
                (admitted, slot, process_group_id, process_admission, None)
            }
        };

        self.emit(started_notification).await;
        if let Err(error) = self
            .record_job_start(&request.thread_id, &policy, adopted, &turn_id)
            .await
        {
            self.fail_runtime(&request.thread_id, process_group_id, "interrupted", None)
                .await;
            return Err(error);
        }

        if let Err(error) = self
            .check_callback_generation(&request.thread_id, origin)
            .await
        {
            self.fail_runtime(&request.thread_id, process_group_id, "interrupted", None)
                .await;
            return Err(error);
        }
        {
            let runtimes = self.runtimes.lock().await;
            if !runtimes.get(&request.thread_id).is_some_and(|runtime| {
                runtime.process_group_id == process_group_id && runtime.running_turn().is_some()
            }) {
                return Err(TurnStartError::internal(
                    "Claude runtime stopped before its input was submitted",
                ));
            }
        }
        if matches!(origin, TurnOrigin::Queued) {
            let marked = match prepared.input_id() {
                Some(id) => {
                    self.mark_queued_written(&request.thread_id, id, process_group_id)
                        .await
                }
                None => Err(TurnStartError::internal(
                    "a queued message has no client id",
                )),
            };
            if let Err(error) = marked {
                self.fail_runtime(&request.thread_id, process_group_id, "interrupted", None)
                    .await;
                return Err(error);
            }
        }
        let pending = match self
            .submit_callback_input(
                &request.thread_id,
                &policy,
                origin,
                slot,
                Arc::clone(&prepared),
            )
            .await
        {
            Ok(pending) => pending,
            Err(error) => {
                self.fail_runtime(&request.thread_id, process_group_id, "interrupted", None)
                    .await;
                return Err(error);
            }
        };
        drop(admitted);
        if let Err(err) = pending.written().await {
            if InputWriter::is_stalled(&err) {
                process_admission.accept();
                self.remember_parent(&request, origin, stop_generation)
                    .await;
                return Err(self.input_stalled(
                    &request.thread_id,
                    process_group_id,
                    "turn/start",
                    err,
                ));
            }
            self.fail_runtime(
                &request.thread_id,
                process_group_id,
                "failed",
                Some(format!("failed writing Claude prompt: {err}")),
            )
            .await;
            return Err(TurnStartError {
                data: None,
                code: RpcCode::Internal,
                message: format!("failed writing Claude prompt: {err}"),
            });
        }

        self.ensure_runtime_current(&request.thread_id, process_group_id)
            .await?;
        process_admission.accept();
        self.remember_parent(&request, origin, stop_generation)
            .await;

        // A turn ends when Claude ends it, when the process dies (the stream reader
        // fails the runtime), or when the user interrupts. Deliberately no wall-clock
        // cap: a single turn legitimately runs for hours, and a long silent tool call
        // is indistinguishable from a wedged process, so a timer can only kill healthy
        // work. Codex turns have never had one either.
        info!(
            thread_id = %request.thread_id,
            turn_id = %turn_id,
            pid = process_group_id,
            model = %request.selection.model,
            fast = request.selection.fast,
            first_turn = request.first_turn,
            "claude turn started"
        );
        Ok(turn_id)
    }

    /// Allocates a fresh turn id and its translator for a thread.
    pub(super) fn new_turn(&self, thread_id: &str, cwd: &str) -> (String, TurnTranslator) {
        let turn_id = format!(
            "claude-turn-{}-{}",
            crate::time::unix_millis(),
            self.next_turn_sequence.fetch_add(1, Ordering::Relaxed)
        );
        let translator = TurnTranslator::new(
            thread_id.to_string(),
            turn_id.clone(),
            cwd.to_string(),
            self.settings.auto_compact_window(std::path::Path::new(cwd)),
            crate::time::unix_millis(),
            self.live_prefix_budget.clone(),
        );
        (turn_id, translator)
    }

    /// Folds a dispatched turn into a running agent-initiated one.
    ///
    /// Claude's streaming input joins new input into the active query and the
    /// next `result` closes the combined work, so the CLI's single result must
    /// close exactly one open turn. An agent-initiated turn that has published
    /// an item is completed at the fold point and the dispatched turn takes over
    /// the stream under its own id. One that has published nothing becomes the
    /// dispatched turn and keeps its id, so no empty turn is ever completed.
    /// Returns `Ok(None)` when no agent-initiated turn is running and normal
    /// dispatch applies.
    async fn fold_into_agent_initiated_turn(
        self: &Arc<Self>,
        request: &ClaudeTurnRequest,
        prepared: &Arc<super::input_writer::PreparedInput>,
        origin: TurnOrigin<'_>,
        policy: &super::jobs::LaunchPolicy,
    ) -> Result<Option<String>, TurnStartError> {
        // Cheap first: building a translator reads Claude's settings files, so
        // ordinary dispatch must not pay for it twice.
        let folds = {
            let runtimes = self.runtimes.lock().await;
            runtimes
                .get(&request.thread_id)
                .filter(|runtime| runtime.launch == *policy)
                .and_then(ClaudeRuntime::running_turn)
                .is_some_and(|active| active.agent_initiated)
        };
        if !folds {
            return Ok(None);
        }
        let Some((reserved_group, slot)) = self
            .reserve_warm_input(&request.thread_id, "turn/start")
            .await?
        else {
            return Ok(None);
        };

        let (turn_id, mut translator) = self.new_turn(&request.thread_id, &request.cwd);
        self.record_job_turn(&request.thread_id, policy, &turn_id)
            .await?;
        translator.set_turn_selection(&request.selection);
        let started = translator.turn_started();
        let mut dispatched = RuntimeTurn::new(translator, false, request.input.client_id.clone());

        let (admitted, fold) = {
            let mut runtimes = self.runtimes.lock().await;
            let admitted = self.admit_input(&runtimes)?;
            let fold = runtimes
                .get_mut(&request.thread_id)
                .filter(|runtime| runtime.process_group_id == reserved_group)
                .and_then(|runtime| {
                    let group = runtime.process_group_id;
                    let wake = runtime
                        .running_turn_mut()
                        .filter(|active| active.agent_initiated)?;
                    let wake_turn_id = wake.translator.turn_id().to_owned();
                    if !wake.translator.has_published_item() {
                        wake.take_over(request);
                        return Some((group, wake_turn_id, None));
                    }
                    wake.set_phase(TurnPhase::Finishing);
                    wake.translator.end_live_state();
                    let mut completed = wake.translator.turn_completed("completed", None, None);
                    annotate_agent_initiated(&mut completed, None);
                    Some((group, wake_turn_id, Some(completed)))
                });
            (admitted, fold)
        };
        // The agent-initiated turn ended while the translator was being built;
        // the normal dispatch path applies.
        let Some((process_group_id, wake_turn_id, completed)) = fold else {
            return Ok(None);
        };
        let (turn_id, mut process_admission) = if let Some(completed) = completed {
            let completed = self.record(completed).await;
            let folded = {
                let mut runtimes = self.runtimes.lock().await;
                match runtimes
                    .get_mut(&request.thread_id)
                    .filter(|runtime| runtime.process_group_id == process_group_id)
                {
                    Some(runtime)
                        if runtime.active_turn.as_ref().is_some_and(|active| {
                            active.phase == TurnPhase::Finishing
                                && active.translator.turn_id() == wake_turn_id
                        }) =>
                    {
                        if !runtime.matches(request) {
                            debug!(
                                thread_id = %request.thread_id,
                                requested = %request.selection,
                                running_settings = ?runtime.settings,
                                "folded dispatch keeps the running Claude configuration"
                            );
                        }
                        if let Some(wake) = &runtime.active_turn {
                            dispatched.translator.set_folder(wake.translator.folder());
                        }
                        runtime.active_turn = Some(dispatched);
                        true
                    }
                    _ => false,
                }
            };
            self.turn_settled.notify_waiters();
            if !folded {
                self.publish(completed).await;
                return Ok(None);
            }
            let process_admission =
                ProcessAdmission::new(process_group_id, Arc::clone(&self.process_registry));
            self.publish(completed).await;
            self.emit(started).await;
            (turn_id, process_admission)
        } else {
            let process_admission =
                ProcessAdmission::new(process_group_id, Arc::clone(&self.process_registry));
            if let Err(error) = self
                .record_job_turn(&request.thread_id, policy, &wake_turn_id)
                .await
            {
                self.fail_runtime(&request.thread_id, process_group_id, "interrupted", None)
                    .await;
                return Err(error);
            }
            (wake_turn_id, process_admission)
        };

        if let Err(error) = self
            .check_callback_generation(&request.thread_id, origin)
            .await
        {
            self.fail_runtime(&request.thread_id, process_group_id, "interrupted", None)
                .await;
            return Err(error);
        }
        {
            let runtimes = self.runtimes.lock().await;
            if !runtimes.get(&request.thread_id).is_some_and(|runtime| {
                runtime.process_group_id == process_group_id && runtime.running_turn().is_some()
            }) {
                return Err(TurnStartError::internal(
                    "Claude runtime stopped before its input was submitted",
                ));
            }
        }
        let pending = match self
            .submit_callback_input(
                &request.thread_id,
                policy,
                origin,
                slot,
                Arc::clone(prepared),
            )
            .await
        {
            Ok(pending) => pending,
            Err(error) => {
                self.fail_runtime(&request.thread_id, process_group_id, "interrupted", None)
                    .await;
                return Err(error);
            }
        };
        drop(admitted);
        if let Err(err) = pending.written().await {
            if InputWriter::is_stalled(&err) {
                process_admission.accept();
                return Err(self.input_stalled(
                    &request.thread_id,
                    process_group_id,
                    "turn/start",
                    err,
                ));
            }
            self.fail_runtime(
                &request.thread_id,
                process_group_id,
                "failed",
                Some(format!("failed writing Claude prompt: {err}")),
            )
            .await;
            return Err(TurnStartError {
                data: None,
                code: RpcCode::Internal,
                message: format!("failed writing Claude prompt: {err}"),
            });
        }
        self.ensure_runtime_current(&request.thread_id, process_group_id)
            .await?;
        process_admission.accept();
        info!(
            thread_id = %request.thread_id,
            turn_id = %turn_id,
            pid = process_group_id,
            folded_into_agent_initiated = true,
            "claude turn started"
        );
        Ok(Some(turn_id))
    }

    /// Adds user guidance to the active turn through Claude's documented
    /// stream-json input channel. Intermediate result frames stay inside the
    /// same RemoteCoder turn until every queued input has been processed.
    pub(crate) async fn steer(
        &self,
        thread_id: &str,
        expected_turn_id: &str,
        input: &ClaudeUserInput,
    ) -> Result<(), TurnControlError> {
        let lifecycle = self.lifecycles.lock(thread_id).await;
        let (admitted, writer, process_group_id, policy, steering_open) = {
            let runtimes = self.runtimes.lock().await;
            let admitted = self.admit_input(&runtimes)?;
            let Some(runtime) = runtimes.get(thread_id) else {
                return Err(TurnControlError::NotRunning {
                    message: format!("thread {thread_id} has no running Claude process"),
                });
            };
            let Some(active) = runtime
                .running_turn()
                .filter(|active| active.translator.turn_id() == expected_turn_id)
            else {
                return Err(TurnControlError::NotRunning {
                    message: format!("thread {thread_id} has no active turn to steer"),
                });
            };
            (
                admitted,
                runtime.input.clone(),
                runtime.process_group_id,
                runtime.launch.clone(),
                Arc::downgrade(&active.steering_open),
            )
        };

        let prepared = InputWriter::prepare_input(input).map_err(TurnStartError::from)?;
        let delivered = match writer.reserve().await {
            Ok(slot) => {
                let pending = self
                    .submit_job_input(thread_id, &policy, prepared, move |prepared| {
                        let ended = || TurnControlError::NotRunning {
                            message: "Claude finished the reply before taking this steer".into(),
                        };
                        let gate = steering_open.upgrade().ok_or_else(ended)?;
                        let open = gate.lock().expect("Claude steering gate poisoned");
                        if !*open {
                            return Err(ended());
                        }
                        Ok(slot.send_input(prepared).map_err(TurnStartError::from)?)
                    })
                    .await?;
                drop(admitted);
                drop(lifecycle);
                pending.written().await
            }
            Err(error) => {
                drop(admitted);
                Err(error)
            }
        };
        if let Err(err) = delivered {
            if InputWriter::is_stalled(&err) {
                return Err(self
                    .input_stalled(thread_id, process_group_id, "turn/steer", err)
                    .into());
            }
            let message = format!("failed steering Claude: {err}");
            self.retire_after_write_failure(thread_id, process_group_id, &message)
                .await;
            return Err(TurnStartError {
                data: None,
                code: RpcCode::Internal,
                message,
            }
            .into());
        }
        self.ensure_runtime_current(thread_id, process_group_id)
            .await?;
        Ok(())
    }

    async fn reserve_warm_input(
        &self,
        thread_id: &str,
        operation: &str,
    ) -> Result<Option<(i32, InputSlot)>, TurnStartError> {
        let warm = self
            .runtimes
            .lock()
            .await
            .get(thread_id)
            .map(|runtime| (runtime.process_group_id, runtime.input.clone()));
        let Some((group, input)) = warm else {
            return Ok(None);
        };
        match input.reserve().await {
            Ok(slot) => Ok(Some((group, slot))),
            Err(error) if InputWriter::is_stalled(&error) => {
                Err(self.input_stalled(thread_id, group, operation, error))
            }
            Err(error) => {
                let message = format!("failed writing Claude prompt: {error}");
                self.retire_after_write_failure(thread_id, group, &message)
                    .await;
                Err(TurnStartError::internal(message))
            }
        }
    }

    pub(super) async fn ensure_runtime_current(
        &self,
        thread: &str,
        group: i32,
    ) -> Result<(), TurnStartError> {
        if self
            .runtimes
            .lock()
            .await
            .get(thread)
            .is_some_and(|runtime| {
                runtime.process_group_id == group
                    && !runtime
                        .active_turn
                        .as_ref()
                        .is_some_and(super::RuntimeTurn::is_stopping)
            })
        {
            Ok(())
        } else {
            Err(TurnStartError {
                data: None,
                code: RpcCode::Unavailable,
                message: "Claude runtime stopped before the operation was confirmed".into(),
            })
        }
    }

    pub(super) fn refuse_while_closing(&self) -> Result<(), TurnStartError> {
        if self
            .process_registry
            .lock()
            .expect("Claude process registry poisoned")
            .closing
        {
            return Err(TurnStartError::owner_stopping());
        }
        Ok(())
    }

    pub(super) fn admit_input(
        &self,
        _runtimes: &MutexGuard<'_, HashMap<String, ClaudeRuntime>>,
    ) -> Result<TaskTrackerToken, TurnStartError> {
        let registry = self
            .process_registry
            .lock()
            .expect("Claude process registry poisoned");
        if registry.closing {
            return Err(TurnStartError::owner_stopping());
        }
        Ok(self.admitted_inputs.token())
    }

    pub(super) async fn reserve_start(
        &self,
        request: &ClaudeTurnRequest,
    ) -> Result<lifecycle::StartReservation, TurnStartError> {
        let runtimes = self.runtimes.lock().await;
        self.refuse_while_closing()?;
        if let Some(active) = runtimes
            .get(&request.thread_id)
            .and_then(|runtime| runtime.active_turn.as_ref())
        {
            return Err(busy(&request.thread_id, active));
        }
        let mut starts = self
            .starting
            .lock()
            .expect("Claude start reservations poisoned");
        if !starts.insert(request.thread_id.clone()) {
            return Err(TurnStartError {
                data: None,
                code: RpcCode::ServerBusy,
                message: format!("thread {} already has a turn starting", request.thread_id),
            });
        }
        Ok(lifecycle::StartReservation {
            thread_id: request.thread_id.clone(),
            starts: Arc::clone(&self.starting),
        })
    }

    pub(crate) async fn mint_session(&self) -> anyhow::Result<String> {
        let session_uuid = new_session_uuid();
        self.conversation_index
            .record_minted(&claude_thread_id(&session_uuid))
            .await?;
        Ok(session_uuid)
    }

    pub(crate) async fn record_fork_note(
        &self,
        thread_id: &str,
        note: String,
    ) -> anyhow::Result<()> {
        self.conversation_index
            .record_fork_note(thread_id, note)
            .await
    }

    pub(crate) async fn record_fork_origin(
        &self,
        thread_id: &str,
        source: &str,
    ) -> anyhow::Result<()> {
        self.conversation_index
            .record_fork_origin(thread_id, source)
            .await
    }

    pub(crate) async fn fork_origin(&self, thread_id: &str) -> anyhow::Result<Option<String>> {
        self.conversation_index.fork_origin(thread_id).await
    }

    pub(crate) fn is_minted(&self, thread_id: &str) -> anyhow::Result<bool> {
        self.conversation_index.is_minted(thread_id)
    }

    pub(crate) async fn record_job_session(
        &self,
        thread_id: &str,
        job_id: &crate::agents::jobs::model::JobId,
    ) -> anyhow::Result<()> {
        self.conversation_index
            .record_job_session(thread_id, job_id)
            .await
    }

    pub(crate) fn creation_origin(
        &self,
        thread_id: &str,
    ) -> anyhow::Result<Option<crate::providers::claude::conversation_index::SessionOrigin>> {
        self.conversation_index.creation_origin(thread_id)
    }

    pub(crate) async fn fork_thread_records(
        &self,
        source_id: &str,
        target_id: &str,
        history: crate::providers::claude::conversation_index::ForkHistory,
    ) -> anyhow::Result<()> {
        self.conversation_index
            .fork_thread(source_id, target_id, history)
            .await
    }

    pub(crate) fn session_history(&self, cwd: &str, session_uuid: &str) -> Option<PathBuf> {
        crate::providers::claude::timeline::session_path_from_cwd(
            &self.settings.claude_home,
            cwd,
            session_uuid,
        )
        .ok()
        .flatten()
    }
}

fn busy(thread_id: &str, active: &RuntimeTurn) -> TurnStartError {
    TurnStartError {
        data: None,
        code: RpcCode::ServerBusy,
        message: format!(
            "thread {thread_id} already has turn {} running",
            active.translator.turn_id()
        ),
    }
}
