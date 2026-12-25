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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub marks: Option<Vec<ImageMark>>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum MarkArea {
    Point(NormalizedPoint),
    Box(NormalizedBox),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "MarkFields", into = "MarkFields")]
pub struct ImageMark {
    pub number: u32,
    pub attachment_id: AttachmentId,
    pub attachment_digest: ContentDigest,
    pub area: MarkArea,
    pub note: String,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct MarkFields {
    number: u32,
    attachment_id: AttachmentId,
    attachment_digest: ContentDigest,
    #[serde(skip_serializing_if = "Option::is_none")]
    point: Option<NormalizedPoint>,
    #[serde(rename = "box", skip_serializing_if = "Option::is_none")]
    bounds: Option<NormalizedBox>,
    note: String,
}

impl TryFrom<MarkFields> for ImageMark {
    type Error = &'static str;
    fn try_from(fields: MarkFields) -> Result<Self, Self::Error> {
        let area = match (fields.point, fields.bounds) {
            (Some(point), None) => MarkArea::Point(point),
            (None, Some(bounds)) => MarkArea::Box(bounds),
            _ => return Err("a mark needs either a point or a box"),
        };
        Ok(Self {
            number: fields.number,
            attachment_id: fields.attachment_id,
            attachment_digest: fields.attachment_digest,
            area,
            note: fields.note,
        })
    }
}

impl From<ImageMark> for MarkFields {
    fn from(mark: ImageMark) -> Self {
        let (point, bounds) = match mark.area {
            MarkArea::Point(point) => (Some(point), None),
            MarkArea::Box(bounds) => (None, Some(bounds)),
        };
        Self {
            number: mark.number,
            attachment_id: mark.attachment_id,
            attachment_digest: mark.attachment_digest,
            point,
            bounds,
            note: mark.note,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClarificationReply {
    pub question_event_id: EventId,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark_answers: Option<Vec<MarkAnswer>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarkAnswer {
    pub number: u32,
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

#[test]
fn mark_wire_shapes() {
    let digest = format!("sha256:{}", "a".repeat(64));
    let mark = |area: &str| {
        format!(
            r#"{{"number":1,"attachmentId":"after","attachmentDigest":"{digest}",{area}"note":"n"}}"#
        )
    };
    let point = r#""point":{"x":0.5,"y":0.25},"#;
    let bounds = r#""box":{"x":0.5,"y":0.5,"width":0.5,"height":0.25},"#;
    let both = format!("{point}{bounds}");
    for (area, decodes, writes) in [
        (point, true, true),
        (bounds, true, true),
        (r#""point":{"x":1.5e-05,"y":1},"#, true, true),
        (r#""point":{"x":0.5,"y":0.25},"extra":1,"#, true, false),
        (both.as_str(), false, false),
        ("", false, false),
        (r#""point":{"x":1.5,"y":0.25},"#, false, false),
        (
            r#""box":{"x":0.75,"y":0,"width":0.5,"height":1},"#,
            false,
            false,
        ),
        (
            r#""box":{"x":0,"y":0.75,"width":1,"height":0.5},"#,
            false,
            false,
        ),
        (
            r#""box":{"x":0.5,"y":0.5,"width":0,"height":0.5},"#,
            false,
            false,
        ),
        (
            r#""box":{"x":0.5,"y":0.5,"width":0.5,"height":-0.5},"#,
            false,
            false,
        ),
        (
            r#""box":{"x":-0.5,"y":0,"width":0.5,"height":0.5},"#,
            false,
            false,
        ),
    ] {
        let raw = mark(area);
        let text = serde_json::from_str::<ImageMark>(&raw).ok();
        let value: Value = serde_json::from_str(&raw).unwrap();
        let tree = serde_json::from_value::<ImageMark>(value.clone()).ok();
        assert_eq!(text, tree, "{raw}");
        assert_eq!(text.is_some(), decodes, "{raw}");
        assert_eq!(decode_write::<ImageMark>(&value).is_ok(), writes, "{raw}");
        if let Some(decoded) = text {
            let again = serde_json::to_string(&decoded).unwrap();
            assert_eq!(serde_json::from_str::<ImageMark>(&again).unwrap(), decoded);
        }
    }
    for marks in [String::new(), format!(r#","marks":[{}]"#, mark(bounds))] {
        let raw = format!(r#"{{"requestId":"r","baseRevision":1,"text":"t"{marks}}}"#);
        let question: ClarificationQuestion = serde_json::from_str(&raw).unwrap();
        assert_eq!(
            serde_json::to_value(&question).unwrap(),
            serde_json::from_str::<Value>(&raw).unwrap()
        );
    }
}
