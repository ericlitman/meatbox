use crate::invalid;
use meatbox_core::{
    AttemptId, ConversationId, EventAcknowledgement, EventEnvelope, EventId, EventPayload,
    RequestId,
};
use serde::Serialize;
use std::fmt;
use std::io::{self, Write};
use std::process::{Command, Stdio};

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WakeEnvelope {
    pub request_id: RequestId,
    pub event_id: EventId,
    pub event_kind: &'static str,
    pub conversation_id: ConversationId,
    pub next_command: [String; 4],
}

impl WakeEnvelope {
    pub fn new(
        request: &RequestId,
        event: &EventEnvelope,
        question: Option<&EventEnvelope>,
    ) -> io::Result<Self> {
        let (event_kind, id) = match &event.payload {
            EventPayload::Answer(a) => {
                if a.event_id != event.event_id {
                    return Err(invalid("answer event ID mismatch"));
                }
                ("answer", &a.submission.request_id)
            }
            EventPayload::ClarificationQuestion(q) => ("clarificationQuestion", &q.request_id),
            EventPayload::ClarificationReply(reply) => {
                let question = question
                    .filter(|q| {
                        q.event_id == reply.question_event_id
                            && q.conversation_id == event.conversation_id
                    })
                    .ok_or_else(|| invalid("reply does not match its question"))?;
                let EventPayload::ClarificationQuestion(q) = &question.payload else {
                    return Err(invalid("reply anchor is not a question"));
                };
                ("clarificationReply", &q.request_id)
            }
            EventPayload::Cancellation(c) => ("cancellation", &c.request_id),
            EventPayload::RevisionUpdate(u) => ("revisionUpdate", &u.request_id),
        };
        if id != request {
            return Err(invalid("request ID mismatch"));
        }
        Ok(Self {
            request_id: request.clone(),
            event_id: event.event_id.clone(),
            event_kind,
            conversation_id: event.conversation_id.clone(),
            next_command: [
                "meatbox".into(),
                "get".into(),
                "--".into(),
                request.as_str().into(),
            ],
        })
    }

    pub fn write_jsonl(&self, mut output: impl Write) -> io::Result<()> {
        serde_json::to_writer(&mut output, self)?;
        output.write_all(b"\n")?;
        output.flush()
    }

    pub fn exec(&self, command: &mut Command) -> Result<(), SendError> {
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .spawn()
            .map_err(SendError::PreSend)?;
        let written = self.write_jsonl(child.stdin.take().unwrap());
        let status = child.wait().map_err(SendError::Uncertain)?;
        written.map_err(SendError::Uncertain)?;
        if !status.success() {
            return Err(SendError::Uncertain(io::Error::other(format!(
                "delivery hook failed: {status}"
            ))));
        }
        Ok(())
    }
}

/// `PreSend` guarantees the wake had no effect. `Uncertain` means it may have taken effect.
#[derive(Debug)]
pub enum SendError {
    PreSend(io::Error),
    Uncertain(io::Error),
}

/// Carried by the `io::Error` that `deliver` returns while a send's outcome is unknown. Pass
/// `attempt_id` to `reconcile_interrupted`.
#[derive(Debug)]
pub struct UncertainAttempt {
    pub attempt_id: AttemptId,
    pub(crate) cause: Option<io::Error>,
}

impl fmt::Display for UncertainAttempt {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "delivery outcome uncertain; reconcile attempt {}",
            self.attempt_id.as_str()
        )?;
        match &self.cause {
            Some(cause) => write!(f, ": {cause}"),
            None => Ok(()),
        }
    }
}

impl std::error::Error for UncertainAttempt {}

#[derive(Debug, PartialEq)]
pub enum ReconcileResolution {
    ConfirmedNotDelivered,
    ConfirmedDelivered,
}

#[derive(Debug, PartialEq)]
pub enum DeliveryDisposition {
    Delivered,
    Duplicate,
}

#[derive(Debug)]
pub struct DeliveryReceipt {
    pub disposition: DeliveryDisposition,
    pub(crate) acknowledgement: EventAcknowledgement,
    pub(crate) version: u32,
    pub(crate) account: meatbox_core::AccountId,
}

#[derive(Debug, PartialEq)]
pub enum AckEligibility {
    Eligible(EventAcknowledgement),
    StaleOwner,
}
