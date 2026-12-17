use crate::*;
use serde::{de::Error, Deserialize, Deserializer, Serialize};
use serde_json::Value;

pub type MediaCount = u64;

pub const MAX_REPLY_ATTACHMENT_BYTES: u64 = 100 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplyAttachment {
    pub digest: ContentDigest,
    pub filename: String,
    pub media_type: String,
    pub byte_size: u64,
}

impl ReplyAttachment {
    pub fn valid(&self) -> bool {
        let clean = |s: &str| !s.is_empty() && s.trim() == s && !s.chars().any(char::is_control);
        clean(&self.filename)
            && !matches!(self.filename.as_str(), "." | "..")
            && !self.filename.contains(['/', '\\'])
            && clean(&self.media_type)
            && self.byte_size <= MAX_REPLY_ATTACHMENT_BYTES
    }
}

impl AnswerPayload {
    pub fn attachments(&self) -> &[ReplyAttachment] {
        match self {
            Self::Choice(a) => a.attachments.as_deref(),
            Self::Response(a) => a.attachments.as_deref(),
            _ => None,
        }
        .unwrap_or_default()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AnswerSubmission {
    pub request_id: RequestId,
    pub base_revision: u32,
    pub idempotency_key: IdempotencyKey,
    pub answer: AnswerPayload,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum AnswerPayload {
    Choice(ChoiceAnswer),
    Response(ResponseAnswer),
    Permission(PermissionAnswer),
    Subset(SubsetAnswer),
    Rank(RankAnswer),
    Rate(RateAnswer),
    BuildCheck(BuildAnswer),
    #[serde(untagged)]
    Unknown(UnknownAnswer),
}

impl<'de> Deserialize<'de> for AnswerPayload {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(d)?;
        match raw.get("kind").and_then(Value::as_str) {
            Some("choice") => serde_json::from_value(raw).map(Self::Choice),
            Some("response") => serde_json::from_value(raw).map(Self::Response),
            Some("permission") => serde_json::from_value(raw).map(Self::Permission),
            Some("subset") => serde_json::from_value(raw).map(Self::Subset),
            Some("rank") => serde_json::from_value(raw).map(Self::Rank),
            Some("rate") => serde_json::from_value(raw).map(Self::Rate),
            Some("buildCheck") => serde_json::from_value(raw).map(Self::BuildCheck),
            Some(_) => serde_json::from_value(raw).map(Self::Unknown),
            None => return Err(D::Error::missing_field("kind")),
        }
        .map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChoiceAnswer {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_choice_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub custom_response: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    pub scopes: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pins: Option<Vec<AnchoredPin>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub candidate_notes: Option<Vec<CandidateNote>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub flagged_pair_ids: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attachments: Option<Vec<ReplyAttachment>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AnchoredPin {
    pub number: u32,
    pub candidate_id: String,
    pub attachment_id: AttachmentId,
    pub attachment_digest: ContentDigest,
    pub point: NormalizedPoint,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[serde(default, deserialize_with = "optional_count")]
    pub frame_ms: Option<MediaCount>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CandidateNote {
    pub candidate_id: String,
    pub attachment_digest: ContentDigest,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResponseAnswer {
    pub text: String,
    pub wrap_up: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attachments: Option<Vec<ReplyAttachment>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PermissionAnswer {
    pub decision: GrantDecision,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum GrantDecision {
    Approve(Approval),
    Decline,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Approval {
    pub batch_id: String,
    pub batch_revision: u32,
    pub batch_digest: ContentDigest,
    pub total_cap: MoneyAmount,
    pub expires_at: Timestamp,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubsetAnswer {
    pub selected_item_ids: Vec<String>,
    pub permitted_action: PermittedAction,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RankAnswer {
    pub result: RankingResult,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_notes: Option<Vec<MediaItemNote>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaItemNote {
    pub item_id: String,
    pub attachment_digest: ContentDigest,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[serde(default, deserialize_with = "optional_count")]
    pub playhead_ms: Option<MediaCount>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub point: Option<NormalizedPoint>,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum RankingResult {
    Complete(Rankings),
    EarlyStop(PartialRankings),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Rankings {
    pub rankings: Vec<Ranking>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PartialRankings {
    pub feedback: String,
    pub observations: Vec<Ranking>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Ranking {
    pub set_id: String,
    pub preference: Preference,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum Preference {
    Ordered(Ordering),
    NoPreference,
    Broken(BrokenItem),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Ordering {
    pub variant_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RateAnswer {
    pub result: RatingResult,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_notes: Option<Vec<MediaItemNote>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum RatingResult {
    Complete(Ratings),
    EarlyStop(PartialRatings),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Ratings {
    pub ratings: Vec<Rating>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PartialRatings {
    pub feedback: String,
    pub observations: Vec<Rating>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Rating {
    pub item_id: String,
    pub evaluation: Evaluation,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum Evaluation {
    Rated(Score),
    SkippedNegative,
    Broken(BrokenItem),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Score {
    pub value_id: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BrokenItem {
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BuildAnswer {
    pub observed_build: String,
    pub checks: Vec<CheckResult>,
    pub disposition: Disposition,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CheckResult {
    pub id: String,
    pub result: CheckStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    pub attachment_ids: Vec<AttachmentId>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Copy, Eq)]
#[serde(rename_all = "camelCase")]
pub enum CheckStatus {
    Pass,
    Fail,
    Later,
    Untouched,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Copy, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Disposition {
    Approved,
    Rejected,
    NeedsChanges,
    Later,
}
