use super::Gateway;
use crate::providers::ConversationProvider;
use crate::runtime::rpc::RpcClient;
use anyhow::{Context, Result, anyhow};
use serde_json::{Value, json};
use std::time::Duration;

#[derive(Clone, Copy)]
pub(super) enum TitleTurn<'a> {
    Early(&'a str),
    Completed(&'a str),
    Latest,
}

pub(super) struct SideAnswer {
    pub(super) text: String,
    pub(super) usage: Value,
}

impl Gateway {
    pub(super) async fn side_question(
        &self,
        thread: &str,
        turn: TitleTurn<'_>,
        question: &str,
    ) -> Result<SideAnswer> {
        let tail = match (turn, self.switched_chat(thread)) {
            (TitleTurn::Latest, Some(chat)) => self.chat_tail_member(&chat).await?,
            _ => None,
        };
        let thread = tail
            .as_ref()
            .map_or(thread, |member| member.native.as_str());
        match ConversationProvider::for_thread(thread) {
            ConversationProvider::Codex => {
                return self.codex_side_question(thread, turn, question).await;
            }
            ConversationProvider::Antigravity => {
                let provider = self.antigravity().context("Gemini is unavailable")?;
                let text = provider.side_question(thread, question).await?;
                return Ok(SideAnswer {
                    text,
                    usage: Value::Null,
                });
            }
            ConversationProvider::Claude => {}
        }
        let agent = self.claude_agent().context("Claude is unavailable")?;
        let warm = agent
            .side_question(thread, question)
            .await
            .map_err(|error| anyhow!("Claude side question failed: {error}"))?;
        let text = match warm {
            Some(text) => text,
            None => {
                let header = self.review_header(thread).await?;
                let cwd = header["thread"]["cwd"]
                    .as_str()
                    .context("Claude conversation has no working directory")?;
                agent
                    .detached_side_question(thread, cwd, question)
                    .await
                    .map_err(|error| anyhow!("Claude side question failed: {error}"))?
            }
        };
        Ok(SideAnswer {
            text,
            usage: Value::Null,
        })
    }

    async fn codex_side_question(
        &self,
        thread: &str,
        turn: TitleTurn<'_>,
        question: &str,
    ) -> Result<SideAnswer> {
        let latest;
        let expected = match turn {
            TitleTurn::Early(id) | TitleTurn::Completed(id) => id,
            TitleTurn::Latest => {
                latest = self.review_turns(thread, "desc", 1).await?;
                latest["data"][0]["id"]
                    .as_str()
                    .context("the conversation has no turn to name")?
            }
        };
        let _subscription = if !matches!(turn, TitleTurn::Early(_))
            && self.review_header(thread).await?["thread"]["status"]["type"] == "notLoaded"
        {
            let mut params = json!({"threadId":thread,"excludeTurns":true});
            self.admit_native("thread/resume", &mut params)
                .await
                .map_err(|error| super::external_providers::admission_failure(&error))?;
            let mut client = RpcClient::connect(&self.codex).await?;
            let _: Value = client.request("thread/resume", params).await?;
            Some(client)
        } else {
            None
        };
        let sample = self
            .call_control_with_timeout(
                "thread/sample",
                json!({"threadId":thread, "expectedTurnId":expected, "prompt":question,
                "allowInProgressTurn":!matches!(turn, TitleTurn::Completed(_))}),
                Duration::from_secs(35),
            )
            .await?;
        let text = sample["text"]
            .as_str()
            .context("Codex returned no text for the title")?;
        let mut usage = Value::Null;
        for key in ["inputTokens", "cachedInputTokens", "outputTokens"] {
            if let Some(count) = sample[key].as_u64() {
                usage[key] = count.into();
            }
        }
        Ok(SideAnswer {
            text: text.to_owned(),
            usage,
        })
    }
}
