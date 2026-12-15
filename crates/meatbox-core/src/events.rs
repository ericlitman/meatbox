use crate::*;
use serde::{de::Error, Deserialize, Deserializer, Serialize};
use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum TerminalOutcome {
    Answered(Box<AnswerRecord>),
    Cancelled,
    Expired,
    Superseded,
    HandledElsewhere,
}

impl<'de> Deserialize<'de> for TerminalOutcome {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(d)?;
        match raw.get("kind").and_then(Value::as_str) {
            Some("answered") => serde_json::from_value(raw)
                .map(Self::Answered)
                .map_err(D::Error::custom),
            Some("cancelled") => Ok(Self::Cancelled),
            Some("expired") => Ok(Self::Expired),
            Some("superseded") => Ok(Self::Superseded),
            Some("handledElsewhere") => Ok(Self::HandledElsewhere),
            Some(kind) => Err(D::Error::unknown_variant(
                kind,
                &[
                    "answered",
                    "cancelled",
                    "expired",
                    "superseded",
                    "handledElsewhere",
                ],
            )),
            None => Err(D::Error::missing_field("kind")),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AnswerRecord {
    pub event_id: EventId,
    pub answered_at: Timestamp,
    pub submission: AnswerSubmission,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Copy, Eq)]
#[serde(rename_all = "camelCase")]
pub enum DeliveryState {
    Saved,
    TransportAccepted,
    Acknowledged,
    Retired,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EventEnvelope {
    pub event_id: EventId,
    pub owner_consumer_id: ConsumerId,
    pub conversation_id: ConversationId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub supersedes_event_id: Option<EventId>,
    pub delivery: DeliveryState,
    pub payload: EventPayload,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum EventPayload {
    Answer(Box<AnswerRecord>),
    ClarificationQuestion(ClarificationQuestion),
    ClarificationReply(ClarificationReply),
    RevisionUpdate(Box<RevisionUpdate>),
    Cancellation(CancellationRequest),
}

impl<'de> Deserialize<'de> for EventPayload {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(d)?;
        match raw.get("kind").and_then(Value::as_str) {
            Some("answer") => serde_json::from_value(raw).map(Self::Answer),
            Some("clarificationQuestion") => {
                serde_json::from_value(raw).map(Self::ClarificationQuestion)
            }
            Some("clarificationReply") => serde_json::from_value(raw).map(Self::ClarificationReply),
            Some("revisionUpdate") => serde_json::from_value(raw).map(Self::RevisionUpdate),
            Some("cancellation") => serde_json::from_value(raw).map(Self::Cancellation),
            Some(kind) => {
                return Err(D::Error::unknown_variant(
                    kind,
                    &[
                        "answer",
                        "clarificationQuestion",
                        "clarificationReply",
                        "revisionUpdate",
                        "cancellation",
                    ],
                ))
            }
            None => return Err(D::Error::missing_field("kind")),
        }
        .map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EventAcknowledgement {
    pub event_id: EventId,
    pub owner_consumer_id: ConsumerId,
    pub conversation_id: ConversationId,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Clarification {
    pub question: ClarificationQuestion,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reply: Option<ClarificationReply>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClarificationQuestion {
    pub request_id: RequestId,
    pub base_revision: u32,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClarificationReply {
    pub question_event_id: EventId,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RevisionUpdate {
    pub request_id: RequestId,
    pub base_revision: u32,
    pub replacement: DecisionRequest,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AnswerCorrection {
    pub supersedes_event_id: EventId,
    pub submission: AnswerSubmission,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CancellationRequest {
    pub request_id: RequestId,
    pub base_revision: u32,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DraftState {
    pub account_id: AccountId,
    pub request_id: RequestId,
    pub base_revision: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub viewed_item_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_choice_id: Option<String>,
    pub items: Vec<ItemDraft>,
    pub conflict_copies: Vec<ItemDraft>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DraftDocument {
    pub account_id: AccountId,
    pub request_id: RequestId,
    pub base_revision: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_choice_id: Option<String>,
    pub items: Vec<ItemDraft>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub general_note: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reply_text: Option<String>,
    pub scope_extensions: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ask_back_draft: Option<String>,
    pub updated_at: Timestamp,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ItemDraft {
    pub item_id: String,
    pub attachment_digest: ContentDigest,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    pub pins: Vec<NormalizedPoint>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub viewport: Option<NormalizedPoint>,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[serde(default, deserialize_with = "optional_count")]
    pub playhead_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rating_draft: Option<String>,
}
