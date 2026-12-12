use std::sync::Arc;
use tokio::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;

pub(crate) const FAREWELL_QUIET: Duration = Duration::from_millis(1500);
pub(crate) const FAREWELL_MAX_WAIT: Duration = Duration::from_secs(10);
const MAX_REPLY_BYTES: usize = 8 * 1024;
const SIGN_OFFS: &[&str] = &[
    "bye",
    "goodbye",
    "bye bye",
    "bye for now",
    "hej då",
    "talk later",
    "talk soon",
    "hanging up",
    "hanging up now",
];

const LEAD_INS: &[&str] = &[
    "okay",
    "ok",
    "alright",
    "all right",
    "sure",
    "got it",
    "sorry",
    "thanks",
];

fn sign_off_for_user(text: &str, user_name: Option<&str>) -> bool {
    let Some(sentence) = text
        .split(['.', '!', '?'])
        .rfind(|sentence| !words(sentence).is_empty())
    else {
        return false;
    };
    let mut clauses = sentence
        .split(',')
        .map(words)
        .filter(|clause| !clause.is_empty())
        .collect::<Vec<_>>();
    if clauses
        .last()
        .is_some_and(|clause| Some(clause.as_str()) == user_name)
    {
        clauses.pop();
    }
    clauses.pop().is_some_and(|sign_off| {
        SIGN_OFFS.contains(&sign_off.as_str())
            && clauses.iter().all(|clause| {
                LEAD_INS.contains(&clause.as_str()) || Some(clause.as_str()) == user_name
            })
    })
}

fn words(text: &str) -> String {
    text.to_lowercase()
        .split(|character: char| !character.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Cause {
    SignOff,
    Intent,
    Agent,
}

#[derive(Debug, Clone)]
struct PendingClose {
    started: Arc<Instant>,
    cause: Cause,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct FarewellWatch {
    user_name: Option<String>,
    reply: Option<String>,
    reply_finished: bool,
    check: Option<CancellationToken>,
    score: Option<f64>,
    last_output: Option<Instant>,
    pending: Option<PendingClose>,
}

impl FarewellWatch {
    pub(crate) fn for_user(user_name: Option<&str>) -> Self {
        Self {
            user_name: user_name.map(words),
            ..Self::default()
        }
    }

    pub(crate) fn user_speech(&mut self) {
        if let Some(check) = self.check.take() {
            check.cancel();
        }
        self.score = None;
        self.reply = Some(String::new());
        self.reply_finished = false;
        self.cancel_through(Cause::Intent);
    }

    pub(crate) fn user_line(&mut self) -> CancellationToken {
        if self.check.is_some() {
            self.user_speech();
        }
        if !self.reply_finished {
            self.reply.get_or_insert_with(String::new);
        }
        let check = CancellationToken::new();
        self.check = Some(check.clone());
        check
    }

    pub(crate) fn decision(
        &mut self,
        check: &CancellationToken,
        score: f64,
        now: Instant,
    ) -> Option<Arc<Instant>> {
        if check.is_cancelled() {
            return None;
        }
        self.score = Some(score);
        if score >= 0.9 {
            return self.arm(now, Cause::Intent);
        }
        if !self.allow_sign_off() {
            self.cancel_through(Cause::SignOff);
        }
        None
    }

    fn allow_sign_off(&self) -> bool {
        self.score.is_none_or(|score| score >= 0.5)
    }

    pub(crate) fn voice_output(&mut self, now: Instant) {
        self.last_output = Some(now);
    }

    pub(crate) fn voice_delta(&mut self, delta: &str, now: Instant) -> Option<Arc<Instant>> {
        self.voice_output(now);
        let Some(reply) = self.reply.as_mut() else {
            self.cancel_through(Cause::SignOff);
            return None;
        };
        if reply.len().saturating_add(delta.len()) > MAX_REPLY_BYTES {
            self.reply = None;
            self.cancel_through(Cause::SignOff);
            return None;
        }
        reply.push_str(delta);
        if sign_off_for_user(reply, self.user_name.as_deref()) && self.allow_sign_off() {
            self.arm(now, Cause::SignOff)
        } else {
            self.cancel_through(Cause::SignOff);
            None
        }
    }

    pub(crate) fn voice_done(&mut self, text: &str) {
        self.voice_output(Instant::now());
        if self.reply.take().is_some() {
            self.reply_finished = true;
            if !sign_off_for_user(text, self.user_name.as_deref()) {
                self.cancel_through(Cause::SignOff);
            }
        }
    }

    pub(crate) fn agent_requested_close(&mut self, now: Instant) -> Option<Arc<Instant>> {
        self.arm(now, Cause::Agent)
    }

    fn arm(&mut self, now: Instant, cause: Cause) -> Option<Arc<Instant>> {
        if let Some(pending) = self.pending.as_mut() {
            pending.cause = pending.cause.max(cause);
            return None;
        }
        let started = Arc::new(now);
        self.pending = Some(PendingClose {
            started: Arc::clone(&started),
            cause,
        });
        Some(started)
    }

    fn cancel_through(&mut self, cause: Cause) {
        if self
            .pending
            .as_ref()
            .is_some_and(|pending| pending.cause <= cause)
        {
            self.pending = None;
        }
    }

    pub(crate) fn close_at(&self, started: &Arc<Instant>) -> Option<(Instant, &'static str)> {
        let pending = self.pending.as_ref()?;
        if !Arc::ptr_eq(started, &pending.started) {
            return None;
        }
        let start = **started;
        let quiet = self.last_output.unwrap_or(start).max(start) + FAREWELL_QUIET;
        let reason = match pending.cause {
            Cause::Agent => "agent tool",
            Cause::SignOff => "farewell",
            Cause::Intent if !self.reply_finished => {
                return Some((start + FAREWELL_MAX_WAIT, "caller intent"));
            }
            Cause::Intent => "caller intent",
        };
        Some((quiet.min(start + FAREWELL_MAX_WAIT), reason))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_configured_name_can_qualify_a_farewell() {
        for reply in [
            "Bye, Maya Chen!",
            "Maya Chen, bye!",
            "Okay, bye, MAYA CHEN!",
        ] {
            let mut watch = FarewellWatch::for_user(Some("Maya Chen"));
            watch.user_line();
            assert!(
                watch.voice_delta(reply, Instant::now()).is_some(),
                "{reply}"
            );
            let mut neutral = FarewellWatch::for_user(None);
            neutral.user_line();
            assert!(
                neutral.voice_delta(reply, Instant::now()).is_none(),
                "{reply}"
            );
        }
        let mut watch = FarewellWatch::for_user(Some("Maya Chen"));
        watch.user_line();
        assert!(watch.voice_delta("Bye, Taylor!", Instant::now()).is_none());
        watch.user_speech();
        assert!(watch.voice_delta("Bye!", Instant::now()).is_some());
    }

    #[test]
    fn recognizes_the_goodbyes_gpt_live_gave_in_recorded_calls() {
        for reply in [
            " It is HiDPI. Bye!",
            " Okay, hanging up.",
            " Got it. Bye.",
            " Alright, talk later.",
            " Sure, bye for now.",
            " Sorry about that. Hanging up now.",
            " Okay, hanging up now.",
            "Bye-bye!",
            "Hej då!",
        ] {
            assert!(sign_off_for_user(reply, None), "{reply}");
        }
    }

    #[test]
    fn ignores_replies_that_only_mention_a_goodbye() {
        for reply in [
            " Sure, I'll take care of that.",
            "Sure, I'll tell her you said bye.",
            "Okay, I'll text her goodbye.",
            "Done, I texted Maya good night.",
            "It means goodbye.",
            "Do not say bye.",
            "She said, “Talk later.”",
            "She wrote: love you, bye!",
            " Hanging up now would cut off the build. Want me to wait?",
            " Hey Taylor, what's up?",
            "",
        ] {
            assert!(!sign_off_for_user(reply, None), "{reply}");
        }
    }

    #[test]
    fn a_goodbye_answering_the_user_closes_after_a_quiet_moment() {
        let start = Instant::now();
        let mut watch = FarewellWatch::default();
        watch.user_line();
        let ticket = watch.voice_delta("Alright, talk later.", start).unwrap();
        assert_eq!(
            watch.close_at(&ticket),
            Some((start + FAREWELL_QUIET, "farewell"))
        );

        let later = start + Duration::from_secs(3);
        watch.voice_done("Alright, talk later.");
        watch.voice_output(later);
        assert_eq!(
            watch.close_at(&ticket),
            Some((later + FAREWELL_QUIET, "farewell"))
        );
        watch.voice_output(start + Duration::from_secs(30));
        assert_eq!(
            watch.close_at(&ticket),
            Some((start + FAREWELL_MAX_WAIT, "farewell"))
        );
    }

    #[test]
    fn a_late_user_transcript_keeps_the_sign_off_already_streaming() {
        let start = Instant::now();
        let mut watch = FarewellWatch::default();
        watch.user_speech();
        let ticket = watch.voice_delta(" Bye", start).unwrap();
        watch.user_line();
        let punctuation = start + Duration::from_millis(190);
        assert!(watch.voice_delta(".", punctuation).is_none());
        assert_eq!(
            watch.close_at(&ticket),
            Some((punctuation + FAREWELL_QUIET, "farewell"))
        );
    }

    #[test]
    fn speech_after_a_sign_off_cancels_the_goodbye() {
        let start = Instant::now();
        for continuation in [
            (" What else can I help with?", false),
            (" I'll tell her you said that.", true),
        ] {
            let mut watch = FarewellWatch::default();
            watch.user_line();
            assert!(watch.voice_delta(" By", start).is_none());
            let ticket = watch.voice_delta("e.", start).unwrap();
            if continuation.1 {
                watch.voice_done(&format!(" Bye.{}", continuation.0));
            } else {
                watch.voice_delta(continuation.0, start);
            }
            assert_eq!(watch.close_at(&ticket), None);
        }
    }

    #[test]
    fn user_speech_cancels_the_goodbye() {
        let start = Instant::now();
        let mut watch = FarewellWatch::default();
        watch.user_line();
        let ticket = watch.voice_delta("Bye!", start).unwrap();
        watch.user_speech();
        assert_eq!(watch.close_at(&ticket), None);
        assert!(watch.voice_delta("I can stay.", start).is_none());
        watch.voice_done("I can stay.");
        assert!(watch.voice_delta("Bye!", start).is_none());
    }

    #[test]
    fn a_goodbye_that_answers_no_user_line_does_not_arm() {
        let start = Instant::now();
        let mut watch = FarewellWatch::default();
        assert!(watch.voice_delta("Bye!", start).is_none());
        watch.user_line();
        assert!(watch.voice_delta("On it.", start).is_none());
        watch.voice_done("On it.");
        assert!(watch.voice_delta("Done. Bye!", start).is_none());
    }

    #[test]
    fn caller_intent_waits_for_the_reply_and_yields_to_new_speech() {
        let start = Instant::now();
        let mut watch = FarewellWatch::default();
        watch.user_speech();
        let first = watch.user_line();
        let ticket = watch.decision(&first, 0.99, start).unwrap();
        assert_eq!(
            watch.close_at(&ticket).unwrap().0,
            start + FAREWELL_MAX_WAIT
        );
        watch.voice_delta("Take care", start);
        watch.voice_done("Take care");
        assert!(watch.close_at(&ticket).unwrap().0 < start + FAREWELL_MAX_WAIT);
        watch.user_speech();
        assert!(watch.close_at(&ticket).is_none());
        assert!(watch.decision(&first, 1.0, start).is_none());
        let next = watch.user_line();
        watch.decision(&next, 0.10, start);
        assert!(watch.voice_delta("Bye!", start).is_none());
    }

    #[test]
    fn late_caller_final_counts_the_finished_reply_and_a_tool_survives_interruption() {
        let mut watch = FarewellWatch::default();
        watch.user_speech();
        watch.voice_delta("Take care!", Instant::now());
        watch.voice_done("Take care!");
        let check = watch.user_line();
        let now = Instant::now();
        let ticket = watch.decision(&check, 0.95, now).unwrap();
        assert_eq!(
            watch.close_at(&ticket),
            Some((now + FAREWELL_QUIET, "caller intent"))
        );
        assert!(watch.agent_requested_close(now).is_none());
        watch.user_speech();
        assert_eq!(
            watch.close_at(&ticket),
            Some((now + FAREWELL_QUIET, "agent tool"))
        );
    }
}
