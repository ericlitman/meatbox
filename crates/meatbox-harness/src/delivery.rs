use crate::invalid;
use meatbox_core::{
    ConversationId, EventAcknowledgement, EventEnvelope, EventId, EventPayload, RequestId,
};
use serde::Serialize;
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
    pub fn new(request: &RequestId, event: &EventEnvelope) -> io::Result<Self> {
        let (event_kind, id) = match &event.payload {
            EventPayload::Answer(a) => {
                if a.event_id != event.event_id {
                    return Err(invalid("answer event ID mismatch"));
                }
                ("answer", &a.submission.request_id)
            }
            EventPayload::ClarificationQuestion(q) => ("clarificationQuestion", &q.request_id),
            EventPayload::ClarificationReply(_) => ("clarificationReply", request),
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

    pub fn exec(&self, command: &mut Command) -> io::Result<()> {
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .spawn()?;
        let written = self.write_jsonl(child.stdin.take().unwrap());
        let status = child.wait()?;
        written?;
        if !status.success() {
            return Err(io::Error::other(format!("delivery hook failed: {status}")));
        }
        Ok(())
    }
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
