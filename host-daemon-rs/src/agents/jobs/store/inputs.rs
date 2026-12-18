use super::*;
use crate::agents::envelope::display;
use crate::providers::claude::conversation_index::delivery_uuid;
use crate::wire::cluster::AgentAddress;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Form {
    Prompt,
    Message,
    Notice,
    Completion,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Source {
    pub thread_id: String,
    pub form: Form,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
struct Proof {
    host: Option<String>,
    source: Source,
    digest: String,
    bytes: Option<usize>,
}

#[derive(Serialize, Deserialize)]
struct Binding {
    target: ConversationIdentity,
    input: String,
    proof: Proof,
}

#[derive(Default)]
pub(super) struct Inputs(HashMap<ConversationIdentity, HashMap<String, Option<Proof>>>);

pub(super) fn delivery(target: &ConversationIdentity, id: &str) -> String {
    match target.provider {
        Provider::Claude => delivery_uuid(&target.thread_id, id),
        _ => id.to_owned(),
    }
}

impl Proof {
    fn caller(origin: &Origin, form: Form, digest: String, bytes: Option<usize>) -> Option<Self> {
        let (host, conversation) = match origin {
            Origin::Parent { conversation } => (None, conversation),
            Origin::RemoteParent { host, conversation } => (Some(host.clone()), conversation),
            _ => return None,
        };
        Some(Self {
            host,
            source: Source {
                thread_id: conversation.thread_id.clone(),
                form,
            },
            digest,
            bytes,
        })
    }

    fn project(&self, local: &str, text: &str) -> Option<Value> {
        if fingerprint(text.as_bytes()) != self.digest {
            return None;
        }
        let mut value = match self.source.form {
            Form::Prompt => {
                json!({"kind":"message","body":display::body(text).as_deref().unwrap_or(text)})
            }
            Form::Message => json!({"kind":"message","body":display::body(text)?}),
            Form::Notice => json!({"kind":"notice","body":display::body(text)?}),
            Form::Completion => display::result(text)?,
        };
        value["sender"] = json!(AgentAddress {
            host_id: self.host.clone().unwrap_or_else(|| local.into()),
            thread_id: self.source.thread_id.clone()
        });
        Some(value)
    }
}

impl Inputs {
    fn put(&mut self, target: &ConversationIdentity, input: String, proof: Proof) {
        self.0
            .entry(target.clone())
            .or_default()
            .entry(input)
            .and_modify(|stored| {
                if let Some(old) = stored {
                    if old.source != proof.source
                        || old.host != proof.host
                        || old.digest != proof.digest
                    {
                        *stored = None
                    } else if old.bytes.is_none() {
                        old.bytes = proof.bytes
                    }
                }
            })
            .or_insert(Some(proof));
    }

    pub(super) fn message(&mut self, record: &messages::MessageRecord) {
        let Some(resolved) = &record.resolved else {
            return;
        };
        if resolved.remote_recipient.is_some() {
            return;
        }
        let Some(proof) = Proof::caller(
            &record.sender,
            Form::Message,
            record.payload_fingerprint.clone(),
            record.text.as_ref().map(String::len),
        ) else {
            return;
        };
        let target = &resolved.conversation;
        let id = if let Some(next) = &resolved.continuation {
            next.job_id.initial_input_id()
        } else if let Some(id) = &resolved.target_job_id
            && JobId::for_mutation(target.provider, &record.delivery_id)
                .as_ref()
                .ok()
                == Some(id)
        {
            delivery(target, &id.initial_input_id())
        } else {
            delivery(target, &record.delivery_id)
        };
        self.put(target, id, proof);
    }

    pub(super) fn job(&mut self, job: &JobRecord) {
        let Some(thread) = job.execution.conversation() else {
            return;
        };
        if job.source != JobSource::Runtime {
            return;
        }
        if let (Some(origin), SpecEvidence::Known { spec }) = (&job.admission_origin, &job.spec)
            && let Some(proof) = Proof::caller(
                origin,
                Form::Prompt,
                fingerprint(spec.prompt.as_bytes()),
                Some(spec.prompt.len()),
            )
        {
            self.put(thread, job.initial_input_id(), proof);
        }
        let Recipient::Conversation {
            conversation: target,
        } = &job.recipient
        else {
            return;
        };
        let mut record = |payload: &CompletionPayload, form| {
            let (id, digest, bytes) = match payload {
                CompletionPayload::Prepared {
                    delivery_id,
                    fingerprint,
                    text,
                } => (delivery_id, fingerprint, Some(text.len())),
                CompletionPayload::Expired {
                    delivery_id,
                    fingerprint,
                } => (delivery_id, fingerprint, None),
                _ => return,
            };
            self.put(
                target,
                delivery(target, id),
                Proof {
                    host: None,
                    source: Source {
                        thread_id: thread.thread_id.clone(),
                        form,
                    },
                    digest: digest.clone(),
                    bytes,
                },
            );
        };
        for notice in &job.notices {
            record(&notice.payload, Form::Notice)
        }
        if let ExecutionState::Terminal { terminal } = &job.execution
            && let Completion::Required { payload, .. } = &terminal.completion
        {
            record(payload, Form::Completion)
        }
    }
}

impl Inner {
    pub(super) fn load_inputs(&mut self) -> Result<()> {
        let dir = self.root.join("input-origins");
        if !dir.exists() {
            return Ok(());
        }
        for entry in std::fs::read_dir(dir)? {
            let path = entry?.path();
            if path.extension().is_some_and(|ext| ext == "json") {
                match read::<Binding>(&path, MAX_AGENT_BYTES) {
                    Ok(binding) => self
                        .inputs
                        .put(&binding.target, binding.input, binding.proof),
                    Err(error) => {
                        tracing::warn!(%error,"unable to restore agent input attribution")
                    }
                }
            }
        }
        Ok(())
    }

    pub(super) fn retain_input(&self, target: &ConversationIdentity, input: String) -> Result<u64> {
        let Some(Some(proof)) = self
            .inputs
            .0
            .get(target)
            .and_then(|index| index.get(&input))
        else {
            return Ok(0);
        };
        self.save_origin(&Binding {
            target: target.clone(),
            input,
            proof: proof.clone(),
        })
    }

    fn remember(&mut self, binding: Binding) -> Result<()> {
        let Binding {
            target,
            input,
            proof,
        } = &binding;
        if let Some(existing) = self.inputs.0.get(target).and_then(|index| index.get(input)) {
            ensure!(existing.as_ref() == Some(proof), "conflicting input origin");
            return Ok(());
        }
        self.save_origin(&binding)?;
        self.inputs
            .put(&binding.target, binding.input, binding.proof);
        Ok(())
    }

    fn save_origin(&self, binding: &Binding) -> Result<u64> {
        let key = fingerprint(&serde_json::to_vec(&(&binding.target, &binding.input))?);
        let dir = self.root.join("input-origins");
        let path = dir.join(format!("{key}.json"));
        if path.try_exists()? {
            let retained: Binding = read(&path, MAX_AGENT_BYTES)?;
            ensure!(
                retained.target == binding.target
                    && retained.input == binding.input
                    && retained.proof == binding.proof,
                "conflicting retained input origin"
            );
            return Ok(0);
        }
        let bytes = serde_json::to_vec(binding)?;
        ensure!(
            bytes.len() as u64 <= MAX_AGENT_BYTES
                && self.accounted_bytes()? + bytes.len() as u64 + MUTATION_RESERVE
                    <= MAX_STORE_BYTES,
            "agent input evidence budget exhausted"
        );
        private_state::ensure_private_directory(&dir)?;
        private_state::replace(&path, &bytes)?;
        Ok(bytes.len() as u64)
    }
}

impl JobStore {
    pub(crate) async fn has_thread_metadata(&self, target: ConversationIdentity) -> Result<bool> {
        self.access(move |inner| {
            Ok(inner.parents.contains_key(&target) || inner.inputs.0.contains_key(&target))
        })
        .await
    }

    async fn remember(&self, binding: Binding) {
        if let Err(error) = self.access(move |inner| inner.remember(binding)).await {
            tracing::warn!(%error,"agent input attribution unavailable")
        }
    }

    pub(crate) async fn wait_input(
        &self,
        target: ConversationIdentity,
        record: &crate::chats::InputRecord,
        text: &str,
    ) -> Result<()> {
        let binding = Binding {
            target,
            input: record.native_client_id(),
            proof: Proof {
                host: None,
                source: Source {
                    thread_id: record.chat.clone(),
                    form: Form::Message,
                },
                digest: fingerprint(text.as_bytes()),
                bytes: Some(text.len()),
            },
        };
        let id = record.input_id.clone();
        self.access(move |inner| {
            ensure!(
                inner
                    .waits
                    .get(&id)
                    .is_some_and(|wait| matches!(wait.wake, super::waits::Wake::Pending { .. })),
                "wake cancelled"
            );
            inner.remember(binding)
        })
        .await
    }

    pub(crate) async fn remote_input(
        &self,
        target: &ConversationIdentity,
        id: &str,
        text: &str,
        host: &str,
        source: Source,
    ) {
        self.remember(Binding {
            target: target.clone(),
            input: delivery(target, id),
            proof: Proof {
                host: Some(host.to_owned()),
                source,
                digest: fingerprint(text.as_bytes()),
                bytes: Some(text.len()),
            },
        })
        .await;
    }

    pub(crate) async fn resume_input(
        &self,
        target: &ConversationIdentity,
        job: &JobRecord,
        caller: &Origin,
    ) {
        if let SpecEvidence::Known { spec } = &job.spec
            && let Some(proof) = Proof::caller(
                caller,
                Form::Prompt,
                fingerprint(spec.prompt.as_bytes()),
                Some(spec.prompt.len()),
            )
        {
            self.remember(Binding {
                target: target.clone(),
                input: job.initial_input_id(),
                proof,
            })
            .await;
        }
    }

    pub(crate) async fn agent_inputs(
        &self,
        target: ConversationIdentity,
        local: String,
        items: Vec<(Vec<String>, String)>,
    ) -> Result<Vec<Option<Value>>> {
        let proofs = self
            .access(move |inner| {
                let index = inner.inputs.0.get(&target);
                Ok(items
                    .into_iter()
                    .map(|(ids, text)| {
                        let proofs = ids
                            .iter()
                            .map(|id| index?.get(id)?.clone())
                            .collect::<Option<Vec<_>>>()?;
                        Some((proofs, text))
                    })
                    .collect::<Vec<_>>())
            })
            .await?;
        Ok(proofs
            .into_iter()
            .map(|item| {
                let (parts, text) = item?;
                project(&parts, &local, &text)
            })
            .collect())
    }
}

fn project(parts: &[Proof], local: &str, mut text: &str) -> Option<Value> {
    let (last, rest) = parts.split_last()?;
    if rest.is_empty() {
        return last.project(local, text);
    }
    if last.source.form == Form::Completion {
        return None;
    }
    let mut bodies = Vec::new();
    for proof in rest {
        if proof.source != last.source || proof.host != last.host {
            return None;
        }
        let (part, remaining) = text.split_at_checked(proof.bytes?)?;
        bodies.push(proof.project(local, part)?["body"].as_str()?.to_owned());
        text = remaining.strip_prefix('\n')?;
    }
    let mut value = last.project(local, text)?;
    bodies.push(value["body"].as_str()?.to_owned());
    value["body"] = json!(bodies.join("\n"));
    Some(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agents::envelope::{Sender, message};

    #[tokio::test]
    async fn envelope_attribution_survives_reopen_but_not_paste_or_edit() {
        let dir = tempfile::tempdir().unwrap();
        let target = ConversationIdentity {
            provider: Provider::Claude,
            provider_home: ProviderHome::Known {
                path: dir.path().to_owned(),
            },
            thread_id: "child".into(),
        };
        let store = JobStore::open(dir.path().to_owned()).await.unwrap();
        let source = Source {
            thread_id: "parent".into(),
            form: Form::Message,
        };
        let sender = Sender {
            agent_id: "parent",
            provider: "codex",
            host: "remote",
            reply_tool: "message_agent",
            reply_target: "parent",
        };
        let text = message("a", &sender, "browser exited 0").unwrap();
        let second = message("b", &sender, "native exited 1").unwrap();
        store
            .remote_input(&target, "a", &text, "remote", source.clone())
            .await;
        store
            .remote_input(&target, "b", &second, "remote", source)
            .await;
        drop(store);
        let store = JobStore::open(dir.path().to_owned()).await.unwrap();
        let id = delivery(&target, "a");
        let merged = vec![id.clone(), delivery(&target, "b")];
        let values = store
            .agent_inputs(
                target,
                "local".into(),
                vec![
                    (vec![id.clone()], text.clone()),
                    (vec!["paste".into()], text.clone()),
                    (vec![id], second.clone()),
                    (merged, format!("{text}\n{second}")),
                ],
            )
            .await
            .unwrap();
        assert_eq!(
            values[0],
            Some(
                json!({"kind":"message","sender":{"hostId":"remote","threadId":"parent"},"body":"browser exited 0"})
            )
        );
        assert!(values[1].is_none() && values[2].is_none());
        assert_eq!(
            values[3].as_ref().unwrap()["body"],
            "browser exited 0\nnative exited 1"
        );
    }
}
