use super::{
    ClaudeRuntime, ClaudeRuntimeSettings, ClaudeSupervisor, McpRuntimeAccess, ProcessAdmission,
    ProcessRegistry, SpawnedRuntime, TurnStartError, claude_stream_args, runtime_settings_path,
    write_private_file,
};
use crate::ids::is_session_uuid;
use crate::providers::claude::exec::ClaudeCommand;
use crate::providers::claude::supervisor::input_writer::InputWriter;
use crate::providers::claude::translate::narration::SEND_USER_MESSAGE_ENV;
use crate::providers::claude::wake_hold::WakeHold;
use crate::providers::claude::{ClaudeTurnRequest, claude_thread_id, exec as claude_exec};
use crate::rpc::error::RpcCode;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use tokio::process::{ChildStderr, ChildStdin, ChildStdout};
use tokio::sync::Mutex;
use tracing::warn;

const SESSION_STATE_EVENTS_ENV: &str = "CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS";
const BACKGROUND_TASKS_REPORT_RUNNING_ENV: &str = "CLAUDE_CODE_BG_TASKS_REPORT_RUNNING";

pub(super) struct PreparedRuntime {
    command: ClaudeCommand,
    history: Option<PathBuf>,
    resume: Option<String>,
    model_overrides: Option<Value>,
}

impl ClaudeSupervisor {
    fn session_launch_history(
        &self,
        request: &ClaudeTurnRequest,
    ) -> Result<Option<PathBuf>, String> {
        let account = "the host-default profile";
        if !is_session_uuid(&request.session_uuid) {
            return Err(format!(
                "Claude session id {} is not a UUID; refusing to launch it in {account}",
                request.session_uuid
            ));
        }
        if request.first_turn {
            return match self.is_minted(&claude_thread_id(&request.session_uuid)) {
                Ok(true) => Ok(None),
                Ok(false) => Err(format!(
                    "Claude history for session {} is missing from {account} ({}) and this gateway did not create that session; refusing to start a new conversation under an existing id",
                    request.session_uuid,
                    self.settings.claude_home.display()
                )),
                Err(error) => Err(format!(
                    "Claude session {} has an unreadable creation record in {account}: {error:#}; refusing to launch it",
                    request.session_uuid
                )),
            };
        }
        let history = crate::providers::claude::timeline::find_session_path(
            &request.session_uuid,
            &self.settings.claude_home,
        )
        .map_err(|error| {
            format!(
                "Claude history lookup for session {} in {account} failed: {error:#}",
                request.session_uuid
            )
        })?;
        history.map(Some).ok_or_else(|| {
            format!(
                "Claude history for session {} is missing from {account}: expected {} for cwd {}; refusing to start a new conversation",
                request.session_uuid,
                crate::providers::claude::timeline::session_path_for_cwd(
                    &self.settings.claude_home,
                    &request.cwd,
                    &request.session_uuid
                ).display(),
                request.cwd
            )
        })
    }

    /// Spawns `command` as the leader of its own process group, registered
    /// so shutdown reaches it and reaped when it exits. The returned admission
    /// kills the group when dropped unless the caller accepts it.
    pub(super) fn spawn_group(
        &self,
        registry: &mut ProcessRegistry,
        mut command: ClaudeCommand,
    ) -> std::io::Result<OwnedGroup> {
        if registry.closing {
            return Err(std::io::Error::other("Claude runtime owner is stopping"));
        }
        command.kill_on_drop(false);
        // Own the whole tree so an interrupt reaches the agent's tool children.
        unsafe {
            command.pre_exec(|| {
                nix::unistd::setsid().map_err(std::io::Error::other)?;
                Ok(())
            });
        }
        let mut child = command.spawn()?;
        let process_group_id = child
            .id()
            .ok_or_else(|| std::io::Error::other("claude exited before it could be tracked"))?
            as i32;
        let admission = ProcessAdmission::new(process_group_id, Arc::clone(&self.process_registry));
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        let identity = crate::platform::process::identify_instance(process_group_id);
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        let identity: anyhow::Result<Option<crate::platform::process::ProcessInstance>> = Ok(None);
        let (reaped, reap_state) = tokio::sync::watch::channel(ReapState::Running);
        let stdin = child.stdin.take();
        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        registry.groups.insert(process_group_id);
        let processes = Arc::clone(&self.process_registry);
        self.reapers.spawn(async move {
            let outcome = match child.wait().await {
                Ok(status) => ReapState::Exited(status),
                Err(error) => {
                    warn!(process_group_id, %error, "reaping Claude child failed");
                    ReapState::Failed(error.to_string())
                }
            };
            reaped.send_replace(outcome);
            processes
                .lock()
                .expect("Claude process registry poisoned")
                .groups
                .remove(&process_group_id);
        });
        let group = OwnedGroup {
            admission,
            process_group_id,
            process_identity: identity.map_err(std::io::Error::other)?,
            reaped: reap_state,
            stdin,
            stdout,
            stderr,
        };
        Ok(group)
    }

    pub(super) async fn recover_stored_cwd(
        &self,
        request: &mut ClaudeTurnRequest,
        launch: &super::jobs::LaunchPolicy,
    ) -> Result<(), TurnStartError> {
        match fs::metadata(&request.cwd) {
            Ok(_) => return Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => {
                return Err(TurnStartError {
                    data: None,
                    code: RpcCode::InvalidParams,
                    message: format!(
                        "Claude working directory {} is unavailable: {error}",
                        request.cwd
                    ),
                });
            }
        }
        if request.first_turn
            || !matches!(launch.scope(), crate::agents::jobs::model::ToolScope::Full)
        {
            return Ok(());
        }
        let session_uuid = request.session_uuid.clone();
        let cwd = request.cwd.clone();
        let home = self.settings.claude_home.clone();
        let replacement = tokio::task::spawn_blocking(move || {
            let Some(path) =
                crate::providers::claude::timeline::find_session_path(&session_uuid, &home)?
            else {
                return Ok(None);
            };
            crate::providers::claude::timeline::existing_recorded_cwd(&path, &session_uuid, &cwd)
        })
        .await
        .map_err(|error| TurnStartError {
            data: None,
            code: RpcCode::Internal,
            message: format!("Claude cwd recovery failed for {}: {error}", request.cwd),
        })?
        .map_err(|error| TurnStartError {
            data: None,
            code: RpcCode::Internal,
            message: format!("Claude cwd recovery failed for {}: {error:#}", request.cwd),
        })?;
        if let Some(cwd) = replacement {
            self.journal.runtime(
                "cwd_recovered",
                json!({
                    "threadId": request.thread_id,
                    "previousCwd": request.cwd,
                    "cwd": cwd,
                    "source": "exactSessionTranscript",
                }),
            );
            request.cwd = cwd;
        }
        Ok(())
    }

    pub(super) fn validate_runtime_launch(
        &self,
        request: &ClaudeTurnRequest,
    ) -> Result<Option<PathBuf>, TurnStartError> {
        let history = match self.session_launch_history(request) {
            Ok(history) => history,
            Err(message) => {
                self.journal.runtime(
                    "spawn_refused",
                    json!({
                        "threadId": request.thread_id,
                        "sessionUuid": request.session_uuid,
                        "cwd": request.cwd,
                        "firstTurn": request.first_turn,
                        "error": message,
                    }),
                );
                return Err(TurnStartError {
                    data: None,
                    code: RpcCode::InvalidParams,
                    message,
                });
            }
        };
        let metadata = fs::metadata(&request.cwd).map_err(|error| TurnStartError {
            data: None,
            code: RpcCode::InvalidParams,
            message: format!(
                "Claude working directory {} is unavailable: {error}",
                request.cwd
            ),
        })?;
        if !metadata.is_dir() {
            return Err(TurnStartError {
                data: None,
                code: RpcCode::InvalidParams,
                message: format!(
                    "Claude working directory {} is not a directory",
                    request.cwd
                ),
            });
        }
        Ok(history)
    }

    pub(super) async fn prepare_runtime(
        &self,
        request: &ClaudeTurnRequest,
        launch: &super::jobs::LaunchPolicy,
        route: &claude_exec::Route,
    ) -> Result<PreparedRuntime, TurnStartError> {
        let history = self.validate_runtime_launch(request)?;
        let model_overrides = self.model_overrides(route).await?;
        self.prepare_process(request, launch, history.as_deref(), route, model_overrides)
            .map_err(|err| TurnStartError {
                data: None,
                code: RpcCode::Internal,
                message: format!("failed to spawn claude in {}: {err}", request.cwd),
            })
    }

    fn prepare_process(
        &self,
        request: &ClaudeTurnRequest,
        launch: &super::jobs::LaunchPolicy,
        history: Option<&Path>,
        route: &claude_exec::Route,
        model_overrides: Option<Value>,
    ) -> std::io::Result<PreparedRuntime> {
        let mut resume = None;
        if let Some(history) = history {
            let expected = crate::providers::claude::timeline::session_path_for_cwd(
                &self.settings.claude_home,
                &request.cwd,
                &request.session_uuid,
            );
            if history != expected && history.canonicalize().ok() != expected.canonicalize().ok() {
                resume = Some(history.canonicalize()?.to_string_lossy().into_owned());
            }
        }
        let mut command = claude_exec::command_on_route(
            &self.settings,
            &[],
            route,
            request.claude_account.as_deref(),
            Some(&request.thread_id),
        )?;
        launch.apply_env(&mut command);
        if let Some(vars) = crate::changes::capture::hook::configuration() {
            command.envs(vars);
        }
        command.env(SEND_USER_MESSAGE_ENV, "1");
        command.env(SESSION_STATE_EVENTS_ENV, "1");
        command.env(BACKGROUND_TASKS_REPORT_RUNNING_ENV, "0");
        if !self.settings.mcp_endpoint.is_empty() {
            let endpoint =
                reqwest::Url::parse(&self.settings.mcp_endpoint).map_err(std::io::Error::other)?;
            let port = endpoint
                .port_or_known_default()
                .ok_or_else(|| std::io::Error::other("Gateway callback port is unavailable"))?;
            command.env(
                "REMOTE_CODER_PARENT_CONTEXT",
                json!({
                    "thread_id": request.thread_id,
                    "port": port,
                })
                .to_string(),
            );
        }
        command
            .current_dir(&request.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        Ok(PreparedRuntime {
            command,
            history: history.map(Path::to_path_buf),
            resume,
            model_overrides,
        })
    }

    pub(super) fn spawn_runtime(
        &self,
        request: &ClaudeTurnRequest,
        launch: &super::jobs::LaunchPolicy,
        prepared: PreparedRuntime,
    ) -> Result<SpawnedRuntime, TurnStartError> {
        self.spawn_prepared_runtime(request, launch, prepared)
            .map_err(|err| TurnStartError {
                data: None,
                code: RpcCode::Internal,
                message: format!("failed to spawn claude in {}: {err}", request.cwd),
            })
    }

    fn spawn_prepared_runtime(
        &self,
        request: &ClaudeTurnRequest,
        launch: &super::jobs::LaunchPolicy,
        prepared: PreparedRuntime,
    ) -> std::io::Result<SpawnedRuntime> {
        let PreparedRuntime {
            mut command,
            history,
            resume,
            model_overrides,
        } = prepared;
        let wakes = if request.first_turn {
            WakeHold::default()
        } else {
            WakeHold::resuming(
                history
                    .as_ref()
                    .and_then(|path| fs::metadata(path).ok())
                    .map_or(0, |metadata| metadata.len()),
            )
        };
        // Tools ride each spawn: nothing is written to Claude's own config, so
        // they follow the runtime's dimensions and vanish when it retires.
        let mcp = match launch.scope() {
            crate::agents::jobs::model::ToolScope::Full => {
                self.prepare_mcp_access(request, launch, model_overrides.as_ref())
            }
            crate::agents::jobs::model::ToolScope::ReadOnly { .. } => None,
        };
        let mut args = claude_stream_args(
            request,
            mcp.as_ref().map(|access| access.config_path.as_path()),
        );
        if let Some(resume) = resume {
            *args
                .last_mut()
                .expect("Claude stream arguments include the session") = resume;
        }
        let warn_unrecognized_model = model_overrides.is_some();
        if mcp.is_none()
            && let Some(overrides) = model_overrides
        {
            args.extend([
                "--settings".to_owned(),
                json!({"modelOverrides": overrides}).to_string(),
            ]);
        }
        launch.apply_args(&mut args);
        command.args(&args);
        let mut registry = self
            .process_registry
            .lock()
            .expect("Claude process registry poisoned");
        let OwnedGroup {
            admission,
            process_group_id,
            process_identity,
            reaped,
            stdin,
            stdout,
            stderr,
        } = self.spawn_group(&mut registry, command)?;
        let stdin = stdin.ok_or_else(|| std::io::Error::other("Claude stdin was not piped"))?;
        let stdout = stdout.ok_or_else(|| std::io::Error::other("Claude stdout was not piped"))?;
        let stderr_ring = Arc::new(Mutex::new(Vec::new()));

        Ok(SpawnedRuntime {
            admission,
            runtime: ClaudeRuntime {
                claude_account: request.claude_account.clone(),
                input: InputWriter::spawn(stdin),
                pending_controls: HashMap::new(),
                process_group_id,
                process_identity,
                reaped,
                launch: launch.clone(),
                session_uuid: request.session_uuid.clone(),
                settings: Some(ClaudeRuntimeSettings::requested(request)),
                cwd: request.cwd.clone(),
                initialized: false,
                active_turn: None,
                authorized_compaction_after: None,
                background_tasks: Vec::new(),
                session_working: false,
                lifecycle_generation: 1,
                stderr_ring,
                warn_unrecognized_model,
                _mcp: mcp,
                idle: None,
                wakes,
            },
            process_group_id,
            stdout,
            stderr,
        })
    }

    /// Mints this runtime's MCP token and writes the `--mcp-config` file it is
    /// passed. Returns `None` when the file cannot be written, in which case the
    /// turn still runs — without RemoteCoder's tools and session context rather
    /// than not at all.
    pub(super) fn prepare_mcp_access(
        &self,
        request: &ClaudeTurnRequest,
        launch: &super::jobs::LaunchPolicy,
        model_overrides: Option<&Value>,
    ) -> Option<McpRuntimeAccess> {
        let token = self
            .mcp_tokens
            .lease(&request.thread_id, &request.session_uuid);
        // The file name is unrelated to both the session and the token: a
        // retiring runtime deletes its own file by path, and two runtimes for
        // one session must never collide on it.
        let config_path = self
            .settings
            .mcp_config_dir
            .join(format!("{}.json", crate::agents::mcp::config_file_id()));
        let config = json!({
            "mcpServers": {
                crate::agents::tools::NAMESPACE: {
                    "type": "http",
                    "url": self.settings.mcp_endpoint,
                    // In the file, not in argv: the token must not show up in ps.
                    "headers": { "Authorization": format!("Bearer {}", token.value()) },
                }
            }
        });

        let prepared = (|| {
            let executable = crate::providers::claude::notification_hook::validated_executable(
                &std::env::current_exe()?,
            )?;
            let mut settings = json!({"fastMode":request.selection.fast,"hooks":{
                "PreToolUse":crate::providers::claude::notification_hook::hooks(
                    &executable,
                    &config_path,
                    &request.session_uuid,
                ),
            }});
            if let Some(overrides) = model_overrides {
                settings["modelOverrides"] = overrides.clone();
            }
            settings["hooks"]["SessionStart"] = match launch.job() {
                None => crate::providers::claude::session_context::conversation_hooks(
                    &executable,
                    &config_path,
                ),
                Some(_) => {
                    crate::providers::claude::session_context::job_hooks(&executable, &config_path)
                }
            };
            write_private_file(&runtime_settings_path(&config_path), &settings.to_string())?;
            write_private_file(&config_path, &config.to_string())
        })();
        if let Err(error) = prepared {
            self.journal.runtime(
                "notificationToolsUnavailable",
                json!({
                    "threadId":request.thread_id,"reason":"runtimeNotificationSetupFailed"
                }),
            );
            warn!(
                path = %config_path.display(),
                %error,
                "could not write the Claude MCP config; this turn runs without RemoteCoder tools or session context"
            );
            let _ = fs::remove_file(&config_path);
            let _ = fs::remove_file(runtime_settings_path(&config_path));
            return None;
        }

        Some(McpRuntimeAccess {
            _token: token,
            config_path,
        })
    }

    pub(super) fn start_runtime_tasks(
        self: &Arc<Self>,
        thread_id: String,
        process_group_id: i32,
        stdout: ChildStdout,
        stderr: Option<ChildStderr>,
    ) {
        if let Some(stderr) = stderr {
            let agent = Arc::clone(self);
            let thread_id = thread_id.clone();
            self.io_tasks
                .spawn_graceful("Claude stderr", move |shutdown| async move {
                    agent
                        .read_stderr(thread_id, process_group_id, stderr, shutdown)
                        .await;
                    Ok(())
                });
        }
        self.schedule_runtime_start_timeout(thread_id.clone(), process_group_id);
        let agent = Arc::clone(self);
        self.io_tasks
            .spawn_graceful("Claude stdout", move |shutdown| async move {
                agent
                    .read_runtime_stream(thread_id, process_group_id, stdout, shutdown)
                    .await;
                Ok(())
            });
    }
}

pub(super) struct OwnedGroup {
    pub(super) admission: ProcessAdmission,
    pub(super) process_group_id: i32,
    pub(super) process_identity: Option<crate::platform::process::ProcessInstance>,
    pub(super) reaped: tokio::sync::watch::Receiver<ReapState>,
    pub(super) stdin: Option<ChildStdin>,
    pub(super) stdout: Option<ChildStdout>,
    pub(super) stderr: Option<ChildStderr>,
}

#[derive(Clone, Debug)]
pub(super) enum ReapState {
    Running,
    Exited(std::process::ExitStatus),
    Failed(String),
}
