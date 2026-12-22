use super::*;
use std::io::ErrorKind as IoErrorKind;

#[derive(Clone)]
pub(super) enum ForkWork {
    Ask { question: String },
    Detach,
}

pub(super) enum ForkOutcome {
    Answer(String),
    Detached { session_id: String },
}

pub(super) enum ForkError {
    Superseded,
    Failed(RpcError),
}

impl ForkError {
    pub(super) fn capacity() -> Self {
        Self::Failed(RpcError::new(
            RpcCode::Capacity,
            "Too many Gemini forks are running",
        ))
    }

    fn internal(message: impl Into<String>) -> Self {
        Self::Failed(RpcError::new(RpcCode::Internal, message.into()))
    }

    fn into_rpc(self) -> RpcError {
        match self {
            Self::Superseded => RpcError::new(
                RpcCode::Conflict,
                "The Gemini conversation started or ended a turn; retry the fork",
            ),
            Self::Failed(error) => error,
        }
    }
}

pub(crate) struct ThreadCopy {
    pub(crate) thread_id: String,
    pub(crate) resumable: bool,
}

pub(super) struct ForkTarget<'a> {
    pub(super) thread_id: &'a str,
    pub(super) session_id: &'a str,
    pub(super) cwd: &'a Path,
    pub(super) model: &'a str,
    pub(super) launch: &'a TurnLaunch,
}

pub(super) struct SideWorker {
    stop: CancellationToken,
    done: watch::Receiver<bool>,
}

#[derive(Default)]
pub(super) struct ForkCollectors(Mutex<HashMap<String, Collector>>);

struct Collector {
    text: String,
    tool: CancellationToken,
}

impl ForkCollectors {
    pub(super) fn apply(&self, event: AcpEvent) {
        let mut collectors = self.0.lock().expect("Antigravity fork collectors poisoned");
        let Some(collector) = collectors.get_mut(&event.session_id) else {
            return;
        };
        match event.update["sessionUpdate"].as_str() {
            Some("tool_call" | "permission_request") => collector.tool.cancel(),
            Some("agent_message_chunk") => {
                if let Some(text) = event.update["content"]["text"].as_str() {
                    let available = MAX_REPLY_BYTES.saturating_sub(collector.text.len());
                    collector.text.push_str(bounded_prefix(text, available));
                }
            }
            _ => {}
        }
    }
}

impl Antigravity {
    pub(super) fn thread_header(
        &self,
        header: &Header,
        turns: Vec<Value>,
    ) -> Result<Value, RpcError> {
        let mut result = wire::thread(header, turns);
        if let Some(origin) = self
            .store
            .fork_origin(&header.thread_id)
            .map_err(save_error)?
        {
            result["forkedFromId"] = json!(origin);
        }
        Ok(result)
    }

    pub(crate) async fn fork_thread(self: &Arc<Self>, thread_id: &str) -> Result<Value, RpcError> {
        let ForkOutcome::Detached { session_id } =
            self.on_fork(thread_id, ForkWork::Detach).await?
        else {
            unreachable!("Gemini detach returns a session id");
        };
        let source_root = self
            .settings
            .profile_dir
            .join(AntigravitySettings::thread_store(thread_id));
        let new_id = new_thread_id();
        let root = self
            .settings
            .profile_dir
            .join(AntigravitySettings::thread_store(&new_id));
        let file = format!("{session_id}.db");
        let store = Arc::clone(&self.store);
        let source = thread_id.to_owned();
        let owner = Arc::clone(self);
        let (reply, result) = oneshot::channel();
        self.tasks.spawn(async move {
            let preparation = async {
                let snapshot = owner.snapshot(&source).await;
                let folder = root.join("conversations");
                let copied = async {
                    tokio::fs::create_dir_all(&folder).await?;
                    let session = source_root.join("conversations").join(&file);
                    let copy = folder.join(&file);
                    tokio::task::spawn_blocking(move || snapshot_session(&session, &copy)).await?
                }
                .await;
                {
                    let _admission = owner.admission.lock().await;
                    store.add_discard(&source, &session_id).map_err(|error| {
                        if error.is::<super::super::store::DiscardsFull>() {
                            RpcError::new(RpcCode::Capacity, error.to_string())
                        } else {
                            save_error(error)
                        }
                    })?;
                    let active = owner
                        .active
                        .lock()
                        .expect("Antigravity turns poisoned")
                        .contains_key(&source);
                    let side = owner
                        .side
                        .lock()
                        .expect("Antigravity side workers poisoned")
                        .contains_key(&source);
                    if !active && !side {
                        owner.sweep_discards(&source).await?;
                    }
                }
                copied.map_err(save_error)?;
                let mut record = snapshot?;
                store
                    .set_fork_origin(&new_id, &source)
                    .map_err(save_error)?;
                record.thread_id = new_id.clone();
                record.session_id = Some(session_id);
                if let Some(last) = record.turns.last() {
                    let activity = last
                        .steps
                        .last()
                        .map(|step| step.completed_at_ms.unwrap_or(step.started_at_ms))
                        .or(last.completed_at_ms)
                        .unwrap_or(last.started_at_ms);
                    record.updated_at = activity.div_euclid(1000);
                    if last.status == TurnStatus::InProgress {
                        for turn in &mut record.turns {
                            turn.restart = None;
                        }
                        record.settle_unfinished(
                            TurnStatus::Interrupted,
                            "Forked while this response was running",
                            activity,
                        );
                    }
                }
                owner.persist(record).await
            }
            .await;
            let response = match preparation {
                Ok(record) => owner.resumed_thread_response(&record),
                Err(error) => {
                    let _ = tokio::fs::remove_dir_all(&root).await;
                    let _ = store.delete_fork_state(&new_id);
                    Err(error)
                }
            };
            let _ = reply.send(response);
        });
        result
            .await
            .map_err(|_| RpcError::new(RpcCode::Internal, "Gemini fork publication stopped"))?
    }

    pub(crate) async fn fork_through(
        self: &Arc<Self>,
        thread_id: &str,
        turn_id: &str,
        item_id: Option<&str>,
    ) -> Result<ThreadCopy, RpcError> {
        let record = self.snapshot(thread_id).await?;
        let whole = item_id.is_none()
            && record.session_id.is_some()
            && record
                .turns
                .last()
                .is_some_and(|turn| turn.id == turn_id && turn.status != TurnStatus::InProgress);
        if !whole {
            return self.cut_thread(record, turn_id, item_id).await;
        }
        let response = self.fork_thread(thread_id).await?;
        let copy = response["thread"]["id"]
            .as_str()
            .ok_or_else(|| RpcError::new(RpcCode::Internal, "Gemini returned no fork"))?
            .to_owned();
        let last = self.load(&copy).await?.turns.pop();
        if last.is_none_or(|turn| turn.id != turn_id) {
            self.discard_copy(&copy).await?;
            return Err(ForkError::Superseded.into_rpc());
        }
        Ok(ThreadCopy {
            thread_id: copy,
            resumable: true,
        })
    }

    async fn cut_thread(
        &self,
        mut record: ThreadRecord,
        turn_id: &str,
        item_id: Option<&str>,
    ) -> Result<ThreadCopy, RpcError> {
        record
            .cut(turn_id, item_id)
            .map_err(|error| invalid(error.to_string()))?;
        let copy = new_thread_id();
        let source = std::mem::replace(&mut record.thread_id, copy.clone());
        self.store
            .set_fork_origin(&copy, &source)
            .map_err(save_error)?;
        if let Err(error) = self.persist(record).await {
            let _ = self.store.delete_fork_state(&copy);
            return Err(error);
        }
        Ok(ThreadCopy {
            thread_id: copy,
            resumable: false,
        })
    }

    pub(crate) async fn discard_copy(&self, thread_id: &str) -> Result<(), RpcError> {
        let root = self
            .settings
            .profile_dir
            .join(AntigravitySettings::thread_store(thread_id));
        match tokio::fs::remove_dir_all(&root).await {
            Err(error) if error.kind() != IoErrorKind::NotFound => {
                return Err(save_error(error.into()));
            }
            _ => {}
        }
        self.store.remove(thread_id).map_err(save_error)
    }

    pub(crate) async fn side_question(
        self: &Arc<Self>,
        thread_id: &str,
        question: &str,
    ) -> Result<String, RpcError> {
        match self
            .on_fork(
                thread_id,
                ForkWork::Ask {
                    question: question.to_owned(),
                },
            )
            .await?
        {
            ForkOutcome::Answer(text) => Ok(text),
            ForkOutcome::Detached { .. } => unreachable!("a Gemini side question returns text"),
        }
    }

    pub(super) async fn on_fork(
        self: &Arc<Self>,
        thread_id: &str,
        work: ForkWork,
    ) -> Result<ForkOutcome, RpcError> {
        let limit = Duration::from_secs(match &work {
            ForkWork::Ask { .. } => 60,
            ForkWork::Detach => 30,
        });
        tokio::time::timeout(limit, async {
            let mut superseded = false;
            for _ in 0..3 {
                match self.route_fork(thread_id, work.clone()).await {
                    Err(ForkError::Superseded) if !superseded => superseded = true,
                    other => return other.map_err(ForkError::into_rpc),
                }
            }
            Err(ForkError::Superseded.into_rpc())
        })
        .await
        .map_err(|_| RpcError::request_timed_out(limit))?
    }

    async fn route_fork(
        self: &Arc<Self>,
        thread_id: &str,
        work: ForkWork,
    ) -> Result<ForkOutcome, ForkError> {
        let mut rounds = 0;
        loop {
            let admission = self.admission.lock().await;
            self.refuse_when_closing().map_err(ForkError::Failed)?;
            let commands = {
                let active = self.active.lock().expect("Antigravity turns poisoned");
                match active.get(thread_id) {
                    Some(Slot::Starting) => return Err(ForkError::Superseded),
                    Some(Slot::Running(turn)) => {
                        if turn.kind == TurnKind::Compaction {
                            return Err(ForkError::Failed(RpcError::new(
                                RpcCode::Conflict,
                                "Wait for compaction to finish before forking",
                            )));
                        }
                        if turn
                            .record
                            .lock()
                            .expect("Antigravity record poisoned")
                            .session_id
                            .is_none()
                        {
                            return Err(ForkError::Failed(invalid(
                                "This Gemini conversation has no native session",
                            )));
                        }
                        Some(turn.commands.clone())
                    }
                    None => None,
                }
            };
            let (result, response) = oneshot::channel();
            if let Some(commands) = commands {
                commands
                    .try_send(TurnCommand::Fork { work, result })
                    .map_err(|error| match error {
                        mpsc::error::TrySendError::Closed(_) => ForkError::Superseded,
                        mpsc::error::TrySendError::Full(_) => ForkError::capacity(),
                    })?;
                drop(admission);
                return response.await.unwrap_or(Err(ForkError::Superseded));
            }
            let done = self
                .side
                .lock()
                .expect("Antigravity side workers poisoned")
                .get(thread_id)
                .map(|worker| worker.done.clone());
            if let Some(mut done) = done {
                drop(admission);
                rounds += 1;
                if rounds >= 3 {
                    return Err(ForkError::Failed(RpcError::new(
                        RpcCode::Conflict,
                        "A Gemini fork is already running",
                    )));
                }
                let _ = done.wait_for(|done| *done).await;
                continue;
            }
            let record = self.load(thread_id).await.map_err(ForkError::Failed)?;
            if record.session_id.is_none() {
                return Err(ForkError::Failed(invalid(
                    "This Gemini conversation has no native session",
                )));
            }
            let permit = Arc::clone(&self.side_permits)
                .try_acquire_owned()
                .map_err(|_| ForkError::capacity())?;
            let stop = self.closing.child_token();
            let (finished, done) = watch::channel(false);
            self.side
                .lock()
                .expect("Antigravity side workers poisoned")
                .insert(
                    thread_id.to_owned(),
                    SideWorker {
                        stop: stop.clone(),
                        done,
                    },
                );
            let provider = Arc::clone(self);
            let thread = thread_id.to_owned();
            self.tasks.spawn(async move {
                let mut result = result;
                let operation = provider.idle_fork(&record, work, &stop);
                tokio::pin!(operation);
                let outcome = tokio::select! {
                    outcome = &mut operation => outcome,
                    () = result.closed() => { stop.cancel(); operation.await }
                };
                let _admission = provider.admission.lock().await;
                provider
                    .side
                    .lock()
                    .expect("Antigravity side workers poisoned")
                    .remove(&thread);
                if let Err(Ok(ForkOutcome::Detached { session_id })) = result.send(outcome) {
                    let _ = provider.store.add_discard(&thread, &session_id);
                    let _ = provider.sweep_discards(&thread).await;
                }
                drop(permit);
                let _ = finished.send(true);
            });
            drop(admission);
            return response.await.unwrap_or(Err(ForkError::Superseded));
        }
    }

    pub(super) fn preempt_side(&self, thread_id: &str) -> Option<watch::Receiver<bool>> {
        let side = self.side.lock().expect("Antigravity side workers poisoned");
        let worker = side.get(thread_id)?;
        worker.stop.cancel();
        Some(worker.done.clone())
    }

    async fn idle_fork(
        &self,
        record: &ThreadRecord,
        work: ForkWork,
        stop: &CancellationToken,
    ) -> Result<ForkOutcome, ForkError> {
        let session_id = record.session_id.as_deref().ok_or_else(|| {
            ForkError::Failed(invalid("This Gemini conversation has no native session"))
        })?;
        self.sweep_discards(&record.thread_id)
            .await
            .map_err(ForkError::Failed)?;
        let cwd = if record.cwd.is_empty() {
            &self.settings.native_home
        } else {
            Path::new(&record.cwd)
        };
        let side_id = format!("side_{}", crate::ids::new_session_uuid());
        let launch = record
            .turns
            .iter()
            .rev()
            .find_map(|turn| turn.launch.clone())
            .unwrap_or(TurnLaunch::Native);
        let router = match &launch {
            TurnLaunch::Native => None,
            TurnLaunch::Router { route } => {
                let config = self
                    .gemini_router
                    .config()
                    .map_err(|error| ForkError::internal(error.to_string()))?;
                let key = config
                    .key()
                    .map_err(|error| ForkError::internal(error.to_string()))?;
                self.install_router_models(config, &key)
                    .await
                    .map_err(ForkError::internal)?;
                Some((config, route, key))
            }
        };
        if stop.is_cancelled() {
            return Err(ForkError::Superseded);
        }
        let (process, mut events) = AcpProcess::spawn(
            &self.settings,
            &self.account,
            cwd,
            &AntigravitySettings::thread_store(&record.thread_id),
            None,
            router.as_ref().map(
                |(config, route, key)| super::super::acp::RouterEnvironment {
                    base: config.inference_base(),
                    route,
                    key,
                    thread: &record.thread_id,
                    turn: &side_id,
                },
            ),
            Permissions::RejectAll,
        )
        .map_err(|error| ForkError::internal(error.to_string()))?;
        let collectors = ForkCollectors::default();
        let outcome = {
            let task = async {
                initialize(&process).await.map_err(ForkError::internal)?;
                self.perform_fork(
                    &process,
                    &collectors,
                    ForkTarget {
                        thread_id: &record.thread_id,
                        session_id,
                        cwd,
                        model: &record.model,
                        launch: &launch,
                    },
                    work,
                    stop,
                )
                .await
            };
            tokio::pin!(task);
            let cancellation = async {
                stop.cancelled().await;
                tokio::time::sleep(Duration::from_secs(2)).await;
            };
            tokio::pin!(cancellation);
            loop {
                tokio::select! {
                    biased;
                    () = &mut cancellation => break Err(ForkError::Superseded),
                    Some(event) = events.recv() => collectors.apply(event),
                    outcome = &mut task => break outcome,
                }
            }
        };
        process.shutdown().await;
        self.sweep_discards(&record.thread_id)
            .await
            .map_err(ForkError::Failed)?;
        if stop.is_cancelled() {
            if let Ok(ForkOutcome::Detached { session_id }) = outcome {
                self.store
                    .add_discard(&record.thread_id, &session_id)
                    .map_err(|error| ForkError::internal(error.to_string()))?;
                self.sweep_discards(&record.thread_id)
                    .await
                    .map_err(ForkError::Failed)?;
            }
            return Err(ForkError::Superseded);
        }
        outcome
    }

    pub(super) async fn perform_fork(
        &self,
        process: &AcpProcess,
        collectors: &ForkCollectors,
        target: ForkTarget<'_>,
        work: ForkWork,
        stop: &CancellationToken,
    ) -> Result<ForkOutcome, ForkError> {
        let ForkTarget {
            thread_id,
            session_id,
            cwd,
            ..
        } = target;
        let existing = self
            .store
            .discards(thread_id)
            .map_err(|error| ForkError::internal(error.to_string()))?;
        if existing.len() >= 62 {
            return Err(ForkError::capacity());
        }
        let fork = call(
            process,
            "session/fork",
            json!({
                "sessionId":session_id,"cwd":cwd,"mcpServers":[]
            }),
            SESSION_LIMIT,
        )
        .await
        .map_err(ForkError::internal)?;
        let id = fork["sessionId"]
            .as_str()
            .filter(|id| *id != session_id && super::super::store::valid_native_id(id))
            .ok_or_else(|| ForkError::internal("Gemini did not return a valid fork session id"))?;
        let result = match work {
            ForkWork::Ask { question } => {
                self.store
                    .add_discard(thread_id, id)
                    .map_err(|error| ForkError::internal(error.to_string()))?;
                self.ask_on_fork(
                    process,
                    collectors,
                    (id, fork["configOptions"].clone()),
                    &target,
                    question,
                    stop,
                )
                .await
                .map(ForkOutcome::Answer)
            }
            ForkWork::Detach => Ok(ForkOutcome::Detached {
                session_id: id.to_owned(),
            }),
        };
        let closed = call(
            process,
            "session/close",
            json!({"sessionId":id}),
            CONFIG_LIMIT,
        )
        .await;
        if matches!(&result, Ok(ForkOutcome::Detached { .. }))
            && (closed.is_err() || stop.is_cancelled())
        {
            self.store
                .add_discard(thread_id, id)
                .map_err(|error| ForkError::internal(error.to_string()))?;
        }
        if stop.is_cancelled() {
            return Err(ForkError::Superseded);
        }
        let outcome = result?;
        match (outcome, closed) {
            (answer @ ForkOutcome::Answer(_), Err(error)) => {
                tracing::warn!(thread = thread_id, %error, "Closing the Gemini side question failed");
                Ok(answer)
            }
            (_, Err(error)) => Err(ForkError::internal(error)),
            (outcome, Ok(_)) => Ok(outcome),
        }
    }

    async fn ask_on_fork(
        &self,
        process: &AcpProcess,
        collectors: &ForkCollectors,
        (id, config): (&str, Value),
        target: &ForkTarget<'_>,
        question: String,
        stop: &CancellationToken,
    ) -> Result<String, ForkError> {
        let tool = CancellationToken::new();
        collectors
            .0
            .lock()
            .expect("Antigravity fork collectors poisoned")
            .insert(
                id.to_owned(),
                Collector {
                    text: String::new(),
                    tool: tool.clone(),
                },
            );
        let result = tokio::select! {
            biased;
            () = stop.cancelled() => Err(ForkError::Superseded),
            () = tool.cancelled() => Err(ForkError::internal("the side question tried to use a tool")),
            result = async {
                let low = config_choices(&config, "thought_level").next().map(|(id, _)| id.to_owned());
                let model = target.model;
                let selection = match target.launch {
                    TurnLaunch::Router { .. } => self.catalog.lock()
                        .expect("Antigravity catalog poisoned")
                        .efforts.first()
                        .map_or_else(|| model.to_owned(), |effort| format!("{model}-{effort}")),
                    TurnLaunch::Native => model.to_owned(),
                };
                let config = self.confirm(process, id, config, "model", &selection).await?;
                if let Some(low) = low {
                    self.confirm(process, id, config, "thought_level", &low).await?;
                }
                let response = process.call("session/prompt", json!({
                    "sessionId":id,"prompt":[{"type":"text","text":question}]
                })).await.map_err(|error| error.describe())?;
                response.response().await.map_err(|error| error.describe())
            } => result.map_err(ForkError::internal),
        };
        let collector = collectors
            .0
            .lock()
            .expect("Antigravity fork collectors poisoned")
            .remove(id)
            .expect("the fork owns its collector");
        if result.is_err() {
            let _ = process
                .notify("session/cancel", json!({"sessionId":id}))
                .await;
        }
        result.and_then(|_| {
            if collector.text.trim().is_empty() {
                Err(ForkError::internal(
                    "Gemini returned no answer to the side question",
                ))
            } else {
                Ok(collector.text)
            }
        })
    }

    pub(super) async fn sweep_discards(&self, thread_id: &str) -> Result<(), RpcError> {
        let store = Arc::clone(&self.store);
        let root = self
            .settings
            .profile_dir
            .join(AntigravitySettings::thread_store(thread_id));
        let thread_id = thread_id.to_owned();
        tokio::task::spawn_blocking(move || {
            let discards = store.discards(&thread_id)?;
            let mut removed = Vec::new();
            for id in discards {
                let paths = [
                    root.join("conversations").join(format!("{id}.db")),
                    root.join("conversations").join(format!("{id}.db-wal")),
                    root.join("conversations").join(format!("{id}.db-shm")),
                    root.join("brain").join(&id),
                    root.join("annotations").join(format!("{id}.pbtxt")),
                ];
                for (index, path) in paths.into_iter().enumerate() {
                    let result = if index == 3 {
                        std::fs::remove_dir_all(path)
                    } else {
                        std::fs::remove_file(path)
                    };
                    if let Err(error) = result
                        && error.kind() != IoErrorKind::NotFound
                    {
                        return Err(error.into());
                    }
                }
                removed.push(id);
            }
            if !removed.is_empty() {
                store.remove_discards(&thread_id, &removed)?;
            }
            Ok(())
        })
        .await
        .map_err(|error| save_error(error.into()))?
        .map_err(save_error)
    }
}

fn snapshot_session(session: &Path, copy: &Path) -> anyhow::Result<()> {
    let copy = copy
        .to_str()
        .ok_or_else(|| anyhow::anyhow!("The Gemini fork store path is not UTF-8"))?;
    rusqlite::Connection::open_with_flags(session, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)?
        .execute("VACUUM INTO ?1", [copy])?;
    Ok(())
}
