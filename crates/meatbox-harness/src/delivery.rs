use crate::{invalid, T3WorkflowRoute};
use meatbox_core::{
    AccountId, ConversationId, EventAcknowledgement, EventEnvelope, EventId, EventPayload,
    ReplyAttachment, RequestId,
};
use serde::Serialize;
use std::io::{self, Write};
use std::process::{Command, Stdio};

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WakeEnvelope {
    pub account: AccountId,
    pub request_id: RequestId,
    pub event_id: EventId,
    pub event_kind: &'static str,
    pub conversation_id: ConversationId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub t3_workflow: Option<T3WorkflowRoute>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<ReplyAttachment>,
    pub next_command: [String; 5],
}

impl WakeEnvelope {
    pub fn new(
        account: &AccountId,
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
            account: account.clone(),
            request_id: request.clone(),
            event_id: event.event_id.clone(),
            event_kind,
            conversation_id: event.conversation_id.clone(),
            t3_workflow: None,
            attachments: match &event.payload {
                EventPayload::Answer(a) => a.submission.answer.attachments().to_vec(),
                _ => Vec::new(),
            },
            next_command: [
                "meatbox".into(),
                "get".into(),
                format!("--account={}", account.as_str()),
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
    pub(crate) account: AccountId,
}

#[derive(Debug, PartialEq)]
pub enum AckEligibility {
    Eligible(EventAcknowledgement),
    StaleOwner,
}
