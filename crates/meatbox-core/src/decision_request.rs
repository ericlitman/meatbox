use crate::*;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DecisionRequest {
    pub schema_version: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub required_features: Option<Vec<String>>,
    pub identity: Identity,
    pub revision: Revision,
    pub presentation: Presentation,
    pub evidence: Evidence,
    pub authority: Authority,
    pub return_route: ReturnRoute,
    pub interaction: InteractionSpec,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clarifications: Option<Vec<Clarification>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outcome: Option<TerminalOutcome>,
}

impl DecisionRequest {
    pub fn after_digests(&self) -> Option<Vec<ContentDigest>> {
        let InteractionSpec::Choice(spec) = &self.interaction else {
            return None;
        };
        let mut digests: Vec<_> = spec
            .comparison_manifest
            .as_ref()?
            .pairs
            .iter()
            .filter_map(|pair| {
                let after = pair.after_attachment_id.as_ref()?;
                let image = self.evidence.attachments.iter().find(|a| &a.id == after)?;
                image.digest().cloned()
            })
            .collect();
        digests.sort_by(|a, b| a.as_str().cmp(b.as_str()));
        (!digests.is_empty()).then_some(digests)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Identity {
    pub request_id: RequestId,
    pub workspace_id: WorkspaceId,
    pub project_id: ProjectId,
    pub conversation_id: ConversationId,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Revision {
    pub revision: u32,
    pub state: RequestState,
    pub received_at: Timestamp,
    pub updated_at: Timestamp,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<Timestamp>,
    pub content_digest: ContentDigest,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub change_summary: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub invalidated_ids: Option<Vec<String>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Copy, Eq)]
#[serde(rename_all = "camelCase")]
pub enum RequestState {
    Staged,
    Open,
    WaitingForReply,
    Reference,
    Answered,
    Cancelled,
    Expired,
    Superseded,
    HandledElsewhere,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Presentation {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    pub question: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lead: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub what_waits: Option<String>,
    pub project_display: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provenance: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thread_url: Option<ThreadUrl>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sources: Option<Vec<SourceReference>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub if_wrong: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub to_undo: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SourceReferenceKind {
    Issue,
    PullRequest,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SourceReference {
    pub kind: SourceReferenceKind,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub url: SourceUrl,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Evidence {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub declared_item_count: Option<u32>,
    pub attachments: Vec<Attachment>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Attachment {
    pub id: AttachmentId,
    pub media_type: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub accessible_description: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub as_of: Option<Timestamp>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub width_px: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub height_px: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[serde(default, deserialize_with = "optional_count")]
    pub duration_ms: Option<u64>,
    pub blind_safe: bool,
    pub availability: Availability,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub web_brief: Option<WebBriefMetadata>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peaks: Option<Vec<u8>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub transcript_attachment_id: Option<AttachmentId>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebBriefMetadata {
    pub desktop_preferred: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minimum_width_pt: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mobile_summary: Option<String>,
    pub allowed_focus_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum Availability {
    Present(PresentMedia),
    Missing(MissingMedia),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PresentMedia {
    pub digest: ContentDigest,
    #[serde(deserialize_with = "count")]
    pub byte_size: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MissingMedia {
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Authority {
    pub recipient_id: AccountId,
    pub publisher_id: PublisherId,
    pub kind: AuthorityKind,
    pub explicit_project_confirmed: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Copy, Eq)]
#[serde(rename_all = "camelCase")]
pub enum AuthorityKind {
    Informational,
    AdvisoryDecision,
    ExplicitGrant,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReturnRoute {
    pub route_revision: u32,
    pub owner_consumer_id: ConsumerId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verified_conversation_link: Option<String>,
    pub transport: Transport,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Copy, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Transport {
    T3Thread,
    Webhook,
    OutboundConsumer,
    PollOnly,
}
