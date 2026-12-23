use crate::*;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum InteractionSpec {
    Choice(ChoiceSpec),
    Response(ResponseSpec),
    Artifact(ArtifactSpec),
    Permission(Box<PermissionSpec>),
    Subset(SubsetSpec),
    Rank(RankSpec),
    Rate(RateSpec),
    BuildCheck(BuildCheckSpec),
    #[serde(untagged)]
    Unknown(UnknownInteraction),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChoiceSpec {
    pub choices: Vec<Choice>,
    pub allow_custom_response: bool,
    pub optional_scopes: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub recommended_choice_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wrap_up_choice_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note_required: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub comparison_manifest: Option<ComparisonManifest>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ComparisonManifest {
    pub pairs: Vec<ComparisonPair>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ComparisonPair {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub before_attachment_id: Option<AttachmentId>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub after_attachment_id: Option<AttachmentId>,
    pub is_exception: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exception_summary: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Choice {
    pub id: String,
    pub label: String,
    pub effect: String,
    #[serde(default)]
    pub attachment_ids: Vec<AttachmentId>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub non_binding_estimate: Option<NonBindingEstimate>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requires_full_coverage: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NonBindingEstimate {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub price_range: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time_estimate: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tradeoff: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResponseSpec {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt_hint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub suggested_next_steps: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub allow_wrap_up: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactSpec {
    pub what_changed: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_summary: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PermissionSpec {
    pub action: String,
    pub executor_id: String,
    pub batch_id: String,
    pub batch_revision: u32,
    pub batch_digest: ContentDigest,
    pub payer: String,
    pub vendor: String,
    pub unit: String,
    pub quantity: u32,
    pub immutable_inputs: Vec<ContentDigest>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub per_item_cap: Option<MoneyAmount>,
    pub total_cap: MoneyAmount,
    pub fees_included: bool,
    pub max_retries: u32,
    pub refusal_outcome: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubsetSpec {
    pub measurement_time: Timestamp,
    pub baseline: MeasuredQuantity,
    pub target: MeasuredQuantity,
    pub maximum_gain: MeasuredQuantity,
    pub maximum_is_upper_bound: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shared_blocks_note: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exclusions: Option<Vec<String>>,
    pub permitted_action: PermittedAction,
    pub items: Vec<SubsetItem>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Copy, Eq)]
#[serde(rename_all = "camelCase")]
pub enum PermittedAction {
    Recheck,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubsetItem {
    pub id: String,
    pub paths: Vec<String>,
    pub estimated_gain: MeasuredQuantity,
    pub survives: String,
    pub recovery: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RankSpec {
    pub source_revision: u32,
    pub blind: bool,
    pub completion: Completion,
    pub allow_no_preference: bool,
    pub permitted_exceptions: Vec<String>,
    pub sets: Vec<RankSet>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Copy, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Completion {
    All,
    AllowEarlyStop,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RankSet {
    pub id: String,
    pub variants: Vec<StudyItem>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StudyItem {
    pub id: String,
    pub display_label: String,
    pub attachment_id: AttachmentId,
    pub attachment_digest: ContentDigest,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RateSpec {
    pub source_revision: u32,
    pub blind: bool,
    pub completion: Completion,
    pub scale: Vec<ScaleValue>,
    pub allow_negative_skip: bool,
    pub permitted_exceptions: Vec<String>,
    pub items: Vec<StudyItem>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScaleValue {
    pub id: String,
    pub label: String,
    pub meaning: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BuildCheckSpec {
    pub required_build: String,
    pub checks: Vec<BuildCheck>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub previous_later_from_build: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app_link_url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BuildCheck {
    pub id: String,
    pub label: String,
}
