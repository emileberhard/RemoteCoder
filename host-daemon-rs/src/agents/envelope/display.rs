use super::*;
use crate::agents::jobs::model::{EffectEvidence, JobResult};
use serde_json::{Value, json};

struct Cursor<'a>(&'a str);

impl Cursor<'_> {
    fn take(&mut self, prefix: &str) -> Option<()> {
        self.0 = self.0.strip_prefix(prefix)?;
        Some(())
    }

    fn attr(&mut self, name: &str) -> Option<String> {
        self.take(" ")?;
        self.take(name)?;
        self.take("=\"")?;
        let (raw, rest) = self.0.split_once('"')?;
        self.0 = rest;
        Some(
            raw.replace("&quot;", "\"")
                .replace("&lt;", "<")
                .replace("&gt;", ">")
                .replace("&#9;", "\t")
                .replace("&#10;", "\n")
                .replace("&#13;", "\r")
                .replace("&amp;", "&"),
        )
    }

    fn text(&mut self) -> Option<String> {
        self.take("<![CDATA[")?;
        let (text, rest) = self.0.split_once("]]></")?;
        self.0 = rest;
        Some(text.replace("]]]]><![CDATA[>", "]]>"))
    }
}

fn document(text: &str) -> Option<&str> {
    let (payload, tail) = text.rsplit_once("\n  <instructions>")?;
    let instructions = tail.strip_suffix("</instructions>\n</agent_message>")?;
    (!instructions.is_empty() && valid_xml(instructions) && !instructions.contains(['<', '>', '&']))
        .then_some(payload)
}

pub(crate) fn body(text: &str) -> Option<String> {
    let mut xml = Cursor(text);
    xml.take("<agent_message")?;
    let id = xml.attr("id")?;
    xml.take(">\n  <sender")?;
    let sender = Sender {
        agent_id: &xml.attr("id")?,
        provider: &xml.attr("provider")?,
        host: &xml.attr("host")?,
        reply_tool: {
            xml.take(" />\n  <reply")?;
            &xml.attr("tool")?
        },
        reply_target: &xml.attr("target")?,
    };
    xml.take(" />\n  <body>")?;
    let body = xml.text()?;
    (document(&message(&id, &sender, &body).ok()?)? == document(text)?).then_some(body)
}

pub(crate) fn result(text: &str) -> Option<Value> {
    let mut xml = Cursor(text);
    xml.take("<agent_message")?;
    let id = xml.attr("id")?;
    let job = JobId::try_from(id.strip_suffix(":completion")?.to_owned()).ok()?;
    xml.take(" kind=\"completion\">\n  <sender")?;
    xml.attr("id")?;
    xml.attr("provider")?;
    let host = xml.attr("host")?;
    xml.take(" />\n  <completion")?;
    xml.attr("job_id")?;
    let outcome = match xml.attr("outcome")?.as_str() {
        "completed" => JobOutcome::Completed,
        "failed" => JobOutcome::Failed {
            reason: xml.attr("reason")?,
        },
        "stopped" => JobOutcome::Stopped {
            effects: match xml.attr("effects")?.as_str() {
                "notStarted" => EffectEvidence::NotStarted,
                "mayHaveRun" => EffectEvidence::MayHaveRun,
                _ => return None,
            },
        },
        _ => return None,
    };
    xml.take(" />\n  <result")?;
    let evidence = match xml.attr("state")?.as_str() {
        "available" => {
            let truncated = xml.attr("truncated")?.parse().ok()?;
            xml.take(">")?;
            let text = xml.text()?;
            xml.take("result>")?;
            ResultEvidence::Available {
                result: JobResult { text, truncated },
            }
        }
        "unavailable" => {
            let reason = xml.attr("reason")?;
            xml.take(" />")?;
            ResultEvidence::Unavailable { reason }
        }
        "expired" => {
            xml.take(" />")?;
            ResultEvidence::Expired
        }
        _ => return None,
    };
    xml.take("\n  <git")?;
    let git = match xml.attr("state")?.as_str() {
        "unknown" => GitSnapshot::Unknown {
            reason: xml.attr("reason")?,
        },
        "known" => GitSnapshot::Known {
            head: xml.attr("head")?,
            branch: if xml.0.starts_with(" branch") {
                Some(xml.attr("branch")?)
            } else {
                xml.take(" detached=\"true\"")?;
                None
            },
            dirty: xml.attr("dirty")?.parse().ok()?,
        },
        _ => return None,
    };
    xml.take(" />\n  <followup")?;
    let followup = match xml.attr("tool")?.as_str() {
        "spawn_agent --resume" => CompletionFollowup::Continue,
        "message_agent" => CompletionFollowup::Message,
        _ => return None,
    };
    if document(
        &completion(
            &job,
            job.provider(),
            &host,
            &outcome,
            &evidence,
            &git,
            followup,
        )
        .ok()?,
    )? != document(text)?
    {
        return None;
    }
    let mut value = json!(outcome);
    value["outcome"] = value["kind"].take();
    value["kind"] = json!("completion");
    value["result"] = match evidence {
        ResultEvidence::Available { result } => {
            json!({"state":"available","text":result.text,"truncated":result.truncated})
        }
        ResultEvidence::Unavailable { reason } => json!({"state":"unavailable","reason":reason}),
        ResultEvidence::Expired => json!({"state":"expired"}),
    };
    Some(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_writer_output_round_trips() {
        let sender = Sender {
            agent_id: "a",
            provider: "native",
            host: "host",
            reply_tool: "tool",
            reply_target: "a",
        };
        let original = "exit 1 ]]> <body> &";
        let wire = message("x & y", &sender, original).unwrap();
        assert_eq!(body(&wire).as_deref(), Some(original));
        assert!(body(&format!("{wire} extra")).is_none());
        let historical = wire.replace("Use the reply tool", "Use this exact reply tool");
        assert_eq!(body(&historical).as_deref(), Some(original));
        let job = JobId::for_mutation(Provider::Claude, "test").unwrap();
        for evidence in [
            ResultEvidence::Available {
                result: JobResult {
                    text: original.into(),
                    truncated: true,
                },
            },
            ResultEvidence::Expired,
            ResultEvidence::Unavailable {
                reason: "no & <result>".into(),
            },
        ] {
            let wire = completion(
                &job,
                Provider::Claude,
                "h",
                &JobOutcome::Failed {
                    reason: "\"&\n".into(),
                },
                &evidence,
                &GitSnapshot::Unknown {
                    reason: "none".into(),
                },
                CompletionFollowup::Continue,
            )
            .unwrap();
            let parsed = result(&wire).unwrap();
            assert_eq!(parsed["reason"], "\"&\n");
            assert_eq!(parsed["outcome"], "failed");
            assert!(result(&wire.replace("job_id=\"", "job_id=\"invalid")).is_none());
        }
    }
}
