use crate::*;
use serde::{de::DeserializeOwned, Serialize};
use serde_json::{json, Value};
use std::collections::HashSet;

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ValidationIssue {
    pub code: &'static str,
    pub path: String,
    pub message: String,
    pub fix: &'static str,
}
impl ValidationIssue {
    pub(crate) fn new(
        code: &'static str,
        path: impl Into<String>,
        message: impl Into<String>,
        fix: &'static str,
    ) -> Self {
        Self {
            code,
            path: path.into(),
            message: message.into(),
            fix,
        }
    }
}
pub(crate) type Issues = Vec<ValidationIssue>;
pub(crate) fn check(
    issues: &mut Issues,
    ok: bool,
    code: &'static str,
    path: impl Into<String>,
    fix: &'static str,
) {
    if !ok {
        let path = path.into();
        issues.push(ValidationIssue::new(
            code,
            &path,
            format!("{} at {path}.", code.replace('_', " ")),
            fix,
        ));
    }
}

fn unexpected(raw: &Value, decoded: &Value, path: &str, issues: &mut Issues) {
    match (raw, decoded) {
        (Value::Object(input), Value::Object(known)) => {
            for (key, value) in input {
                let pointer = format!("{path}/{}", key.replace('~', "~0").replace('/', "~1"));
                match known.get(key) {
                    Some(child) => unexpected(value, child, &pointer, issues),
                    None => check(
                        issues,
                        false,
                        "unknown_field",
                        pointer,
                        "Remove the field or use its contract spelling.",
                    ),
                }
            }
        }
        (Value::Array(input), Value::Array(known)) => {
            for (i, (a, b)) in input.iter().zip(known).enumerate() {
                unexpected(a, b, &format!("{path}/{i}"), issues)
            }
        }
        (Value::Object(_) | Value::Array(_), _) | (_, Value::Object(_) | Value::Array(_)) => check(
            issues,
            false,
            "invalid_payload",
            path,
            "Send each object and array in its contract shape.",
        ),
        _ => {}
    }
}

pub(crate) fn inspect_write<T: DeserializeOwned + Serialize>(
    raw: &Value,
    issues: &mut Issues,
) -> Option<T> {
    match serde_json::from_value::<T>(raw.clone()) {
        Ok(decoded) => {
            unexpected(raw, &json!(decoded), "", issues);
            Some(decoded)
        }
        Err(error) => {
            let (code, path) = if raw.get("schemaVersion") == Some(&json!(0)) {
                ("invalid_schema_version", "/schemaVersion")
            } else {
                ("invalid_payload", "")
            };
            issues.push(ValidationIssue::new(
                code,
                path,
                error.to_string(),
                "Supply all required fields with their declared types.",
            ));
            None
        }
    }
}

/// Decode a write command and reject fields the typed command would discard.
pub fn decode_write<T: DeserializeOwned + Serialize>(raw: &Value) -> Result<T, Issues> {
    let mut issues = vec![];
    let value = inspect_write(raw, &mut issues);
    value.filter(|_| issues.is_empty()).ok_or(issues)
}

pub(crate) fn inspect_request(
    raw: &Value,
    now: Timestamp,
    issues: &mut Issues,
) -> Option<DecisionRequest> {
    let envelope: VersionedDecisionRequest = inspect_write(raw, issues)?;
    match envelope {
        VersionedEnvelope::Supported(request) => {
            issues.extend(request.validate(now));
            Some(request)
        }
        VersionedEnvelope::Unsupported(_) => {
            issues.extend(envelope.check_write_support());
            None
        }
    }
}

pub fn checked_request(raw: &Value, now: Timestamp) -> Result<DecisionRequest, Issues> {
    let mut issues = vec![];
    let request = inspect_request(raw, now, &mut issues);
    if let Some(request) = &request {
        issues.extend(request.validate_publish_requirements());
    }
    request.filter(|_| issues.is_empty()).ok_or(issues)
}

pub fn validate_publish(raw: &Value, now: Timestamp) -> Issues {
    checked_request(raw, now).err().unwrap_or_default()
}

pub(crate) fn distinct<'a>(mut values: impl Iterator<Item = &'a String>) -> bool {
    let mut seen = HashSet::new();
    values.all(|v| !v.trim().is_empty() && seen.insert(v))
}

fn valid_route_conversation_link(link: &str) -> bool {
    if ThreadUrl::is_t3(link) {
        return true;
    }
    let Some(rest) = link
        .strip_prefix("https://")
        .or_else(|| link.strip_prefix("t3://"))
    else {
        return false;
    };
    valid_address(rest)
        && url::Url::parse(link).is_ok_and(|url| {
            url.username().is_empty()
                && url.password().is_none()
                && url.host_str().is_some_and(|host| !host.is_empty())
        })
}

impl DecisionRequest {
    pub fn conversation_link(&self) -> Option<&str> {
        self.presentation
            .thread_url
            .as_ref()
            .map(ThreadUrl::as_str)
            .or_else(|| {
                self.return_route
                    .verified_conversation_link
                    .as_deref()
                    .filter(|link| valid_route_conversation_link(link))
            })
    }

    fn standalone_poll_only(&self) -> bool {
        self.return_route.transport == Transport::PollOnly
            && self.return_route.verified_conversation_link.is_none()
            && !self
                .return_route
                .owner_consumer_id
                .as_str()
                .starts_with("t3-")
    }

    pub fn validate_publish_requirements(&self) -> Issues {
        let mut issues = vec![];
        check(
            &mut issues,
            matches!(
                self.interaction,
                InteractionSpec::Artifact(_) | InteractionSpec::Unknown(_)
            ) || self.standalone_poll_only()
                || self.conversation_link().is_some(),
            "missing_conversation_link",
            "/presentation/threadUrl",
            "Pass --poll or --wait outside T3, pass --thread-url, set presentation.threadUrl, or \
             publish from a verified T3 conversation.",
        );
        issues
    }

    pub fn validate_for_publish(&self, now: Timestamp) -> Issues {
        let mut issues = self.validate(now);
        issues.extend(self.validate_publish_requirements());
        issues
    }

    pub fn blind(&self) -> bool {
        match &self.interaction {
            InteractionSpec::Rank(spec) => spec.blind,
            InteractionSpec::Rate(spec) => spec.blind,
            _ => false,
        }
    }

    pub fn mark_issues(&self, marks: &[ImageMark]) -> Issues {
        let mut issues = vec![];
        let manifest = match &self.interaction {
            InteractionSpec::Choice(spec) => spec.comparison_manifest.as_ref(),
            _ => None,
        };
        let Some(manifest) = manifest else {
            check(
                &mut issues,
                false,
                "invalid_mark",
                "/marks",
                "Mark a before/after pair.",
            );
            return issues;
        };
        let mut numbers = HashSet::new();
        for (i, mark) in marks.iter().enumerate() {
            check(
                &mut issues,
                mark.number > 0 && numbers.insert(mark.number),
                "invalid_mark",
                format!("/marks/{i}/number"),
                "Give each mark its own number, starting at one.",
            );
            check(
                &mut issues,
                !mark.note.trim().is_empty(),
                "invalid_mark",
                format!("/marks/{i}/note"),
                "Add a note to each mark.",
            );
            let id = &mark.attachment_id;
            let image = manifest
                .image_ids()
                .any(|paired| paired == id)
                .then(|| self.evidence.attachments.iter().find(|a| &a.id == id))
                .flatten()
                .filter(|a| a.media_type.starts_with("image/"));
            check(
                &mut issues,
                image.is_some(),
                "invalid_mark",
                format!("/marks/{i}/attachmentId"),
                "Mark an image of a before/after pair.",
            );
            check(
                &mut issues,
                image.is_none_or(|a| a.digest() == Some(&mark.attachment_digest)),
                "outdated_image",
                format!("/marks/{i}/attachmentDigest"),
                "Mark the current image.",
            );
        }
        issues
    }

    pub fn validate(&self, now: Timestamp) -> Issues {
        let mut issues = self.check_write_support();
        let copy = &self.presentation;
        for (index, source) in copy.sources.iter().flatten().enumerate() {
            check(
                &mut issues,
                !source.label.trim().is_empty()
                    && source
                        .title
                        .as_ref()
                        .is_none_or(|title| !title.trim().is_empty()),
                "invalid_source",
                format!("/presentation/sources/{index}"),
                "Supply a label and omit an empty title.",
            );
        }
        for (key, value) in [("ifWrong", &copy.if_wrong), ("toUndo", &copy.to_undo)] {
            check(
                &mut issues,
                value.as_ref().is_none_or(|text| !text.trim().is_empty()),
                "empty_context",
                format!("/presentation/{key}"),
                "Supply text or omit this field.",
            );
        }
        let revision = &self.revision;
        check(
            &mut issues,
            revision.revision > 0,
            "invalid_revision",
            "/revision/revision",
            "Start revisions at one.",
        );
        check(
            &mut issues,
            revision.revision <= 1
                || revision
                    .change_summary
                    .as_ref()
                    .is_some_and(|s| !s.trim().is_empty()),
            "missing_change_summary",
            "/revision/changeSummary",
            "Describe what changed.",
        );
        check(
            &mut issues,
            !self.presentation.question.trim().is_empty(),
            "missing_question",
            "/presentation/question",
            "Supply a question.",
        );
        check(
            &mut issues,
            self.outcome.as_ref().map(TerminalOutcome::state)
                == revision.state.is_terminal().then_some(revision.state),
            "invalid_outcome",
            "/outcome",
            "Match the terminal state exactly.",
        );
        if let Some(TerminalOutcome::Answered(record)) = &self.outcome {
            issues.extend(self.answer_issues(&record.submission, record.answered_at));
        } else if !revision.state.is_terminal() {
            check(
                &mut issues,
                revision.expires_at.is_none_or(|end| now < end),
                "expired",
                "/revision/expiresAt",
                "Publish a fresh request.",
            );
        }
        if let Some(digest) = canonical_content_digest(self) {
            check(
                &mut issues,
                digest == revision.content_digest,
                "digest_mismatch",
                "/revision/contentDigest",
                "Recompute the digest for this revision.",
            );
        }
        let blind = self.blind();
        let mut ids = HashSet::new();
        for (i, item) in self.evidence.attachments.iter().enumerate() {
            check(
                &mut issues,
                ids.insert(&item.id),
                "duplicate_attachment",
                format!("/evidence/attachments/{i}/id"),
                "Give each attachment a unique ID.",
            );
            if let Some(id) = &item.transcript_attachment_id {
                let path = format!("/evidence/attachments/{i}/transcriptAttachmentId");
                let transcript = self.evidence.attachments.iter().find(|a| &a.id == id);
                check(
                    &mut issues,
                    id != &item.id && transcript.is_some_and(|a| a.digest().is_some()),
                    "missing_evidence",
                    &path,
                    "Reference a different attachment for the transcript.",
                );
                check(
                    &mut issues,
                    !blind || transcript.is_none_or(|a| a.blind_safe),
                    "unsafe_blind_evidence",
                    path,
                    "Use blind-safe evidence.",
                );
            }
        }
        let count = self.validate_interaction(&mut issues);
        let manifest = matches!(
            &self.interaction,
            InteractionSpec::Choice(c) if c.comparison_manifest.is_some()
        );
        check(
            &mut issues,
            manifest
                || self
                    .evidence
                    .declared_item_count
                    .is_none_or(|n| n as usize == count),
            "incomplete_baseline",
            "/evidence/declaredItemCount",
            "Supply every declared item.",
        );
        issues
    }

    fn validate_interaction(&self, issues: &mut Issues) -> usize {
        use InteractionSpec::*;
        let auth = self.authority.kind;
        if !matches!(self.interaction, Permission(_) | Artifact(_) | Unknown(_)) {
            check(
                issues,
                auth == AuthorityKind::AdvisoryDecision,
                "invalid_authority",
                "/authority/kind",
                "Use advisoryDecision for non-grant answers.",
            );
        }
        if !matches!(self.interaction, Artifact(_) | Unknown(_)) {
            check(
                issues,
                self.revision.state != RequestState::Reference,
                "invalid_state",
                "/revision/state",
                "Only artifacts are references.",
            );
        }
        match &self.interaction {
            Choice(spec) => {
                let choices = &spec.choices;
                check(
                    issues,
                    choices.len() >= 2 && distinct(choices.iter().map(|c| &c.id)),
                    "invalid_choices",
                    "/interaction/choices",
                    "Supply at least two distinct choices.",
                );
                check(
                    issues,
                    distinct(spec.optional_scopes.iter()),
                    "invalid_scopes",
                    "/interaction/optionalScopes",
                    "Supply distinct, non-blank scopes.",
                );
                for id in [&spec.recommended_choice_id, &spec.wrap_up_choice_id]
                    .into_iter()
                    .flatten()
                {
                    check(
                        issues,
                        choices.iter().any(|c| &c.id == id),
                        "unknown_choice",
                        "/interaction",
                        "Reference an existing choice.",
                    );
                }
                check(
                    issues,
                    spec.comparison_manifest.is_some()
                        || choices
                            .iter()
                            .all(|c| c.requires_full_coverage != Some(true)),
                    "incomplete_baseline",
                    "/interaction/comparisonManifest",
                    "Declare the comparison pairs that full coverage requires.",
                );
                let paired = |id: &AttachmentId| {
                    spec.comparison_manifest
                        .iter()
                        .flat_map(ComparisonManifest::image_ids)
                        .any(|image| image == id)
                };
                for (i, c) in choices.iter().enumerate() {
                    for (j, id) in c.attachment_ids.iter().enumerate() {
                        let path = format!("/interaction/choices/{i}/attachmentIds/{j}");
                        if paired(id) {
                            check(
                                issues,
                                self.evidence.attachments.iter().any(|a| &a.id == id),
                                "missing_evidence",
                                path,
                                "Reference a declared attachment.",
                            );
                        } else {
                            self.require_attachment(issues, id, None, false, path);
                        }
                    }
                }
                if let Some(manifest) = &spec.comparison_manifest {
                    check(
                        issues,
                        distinct(manifest.pairs.iter().map(|p| &p.id)),
                        "invalid_pairs",
                        "/interaction/comparisonManifest/pairs",
                        "Supply distinct pair IDs.",
                    );
                }
                spec.comparison_manifest
                    .as_ref()
                    .map_or(choices.len(), |m| m.pairs.len())
            }
            Permission(p) => {
                check(
                    issues,
                    auth == AuthorityKind::ExplicitGrant,
                    "invalid_authority",
                    "/authority/kind",
                    "Use explicitGrant for permission.",
                );
                check(
                    issues,
                    self.authority.explicit_project_confirmed,
                    "project_not_confirmed",
                    "/authority/explicitProjectConfirmed",
                    "Confirm the explicit project.",
                );
                check(
                    issues,
                    self.revision.expires_at.is_some(),
                    "missing_expiry",
                    "/revision/expiresAt",
                    "Set an expiry.",
                );
                check(
                    issues,
                    p.quantity > 0,
                    "invalid_quantity",
                    "/interaction/quantity",
                    "Specify at least one unit.",
                );
                check(
                    issues,
                    !p.immutable_inputs.is_empty(),
                    "missing_inputs",
                    "/interaction/immutableInputs",
                    "Supply immutable input hashes.",
                );
                for (key, text) in [
                    ("action", &p.action),
                    ("executorId", &p.executor_id),
                    ("batchId", &p.batch_id),
                    ("unit", &p.unit),
                    ("vendor", &p.vendor),
                    ("payer", &p.payer),
                    ("refusalOutcome", &p.refusal_outcome),
                ] {
                    check(
                        issues,
                        !text.trim().is_empty(),
                        "empty_permission_field",
                        format!("/interaction/{key}"),
                        "Specify the grant scope.",
                    );
                }
                if let Some(cap) = &p.per_item_cap {
                    check(
                        issues,
                        cap.currency == p.total_cap.currency
                            && !p
                                .total_cap
                                .amount
                                .cmp_product(cap.amount, p.quantity)
                                .is_gt(),
                        "invalid_cap",
                        "/interaction/totalCap",
                        "Use the same currency and stay within the per-item cap times quantity.",
                    );
                }
                p.quantity as usize
            }
            Artifact(_) => {
                check(
                    issues,
                    auth == AuthorityKind::Informational,
                    "invalid_authority",
                    "/authority/kind",
                    "Use informational authority.",
                );
                check(
                    issues,
                    matches!(
                        self.revision.state,
                        RequestState::Reference
                            | RequestState::Cancelled
                            | RequestState::Superseded
                            | RequestState::HandledElsewhere
                    ),
                    "invalid_state",
                    "/revision/state",
                    "Use reference state until the artifact is withdrawn.",
                );
                self.evidence.attachments.len()
            }
            Subset(s) => {
                check(
                    issues,
                    !s.items.is_empty() && distinct(s.items.iter().map(|x| &x.id)),
                    "invalid_items",
                    "/interaction/items",
                    "Supply distinct items.",
                );
                check(
                    issues,
                    s.target.unit == s.baseline.unit
                        && s.maximum_gain.unit == s.baseline.unit
                        && s.items
                            .iter()
                            .all(|x| x.estimated_gain.unit == s.baseline.unit),
                    "unit_mismatch",
                    "/interaction",
                    "Use the baseline unit.",
                );
                s.items.len()
            }
            Rank(s) => {
                check(
                    issues,
                    !s.sets.is_empty() && distinct(s.sets.iter().map(|x| &x.id)),
                    "invalid_sets",
                    "/interaction/sets",
                    "Supply distinct sets.",
                );
                for (index, set) in s.sets.iter().enumerate() {
                    self.study_items(
                        issues,
                        &set.variants,
                        s.blind,
                        2,
                        &format!("/interaction/sets/{index}/variants"),
                    );
                }
                s.sets.len()
            }
            Rate(s) => {
                check(
                    issues,
                    s.scale.len() >= 2 && distinct(s.scale.iter().map(|x| &x.id)),
                    "invalid_scale",
                    "/interaction/scale",
                    "Supply at least two distinct scores.",
                );
                self.study_items(issues, &s.items, s.blind, 1, "/interaction/items");
                s.items.len()
            }
            BuildCheck(s) => {
                check(
                    issues,
                    s.app_link_url.as_deref().is_none_or(valid_app_link),
                    "invalid_app_link",
                    "/interaction/appLinkUrl",
                    "Use an https:// or itms-beta:// URL.",
                );
                check(
                    issues,
                    !s.checks.is_empty() && distinct(s.checks.iter().map(|x| &x.id)),
                    "invalid_checks",
                    "/interaction/checks",
                    "Supply distinct checks.",
                );
                s.checks.len()
            }
            Response(_) | Unknown(_) => self.evidence.attachments.len(),
        }
    }
    fn study_items(
        &self,
        issues: &mut Issues,
        items: &[StudyItem],
        blind: bool,
        min: usize,
        path: &str,
    ) {
        check(
            issues,
            items.len() >= min && distinct(items.iter().map(|x| &x.id)),
            "invalid_items",
            path,
            "Supply the required distinct items.",
        );
        for (i, item) in items.iter().enumerate() {
            self.require_attachment(
                issues,
                &item.attachment_id,
                Some(&item.attachment_digest),
                blind,
                format!("{path}/{i}/attachmentId"),
            );
        }
    }
    fn require_attachment(
        &self,
        issues: &mut Issues,
        id: &AttachmentId,
        digest: Option<&ContentDigest>,
        blind: bool,
        path: String,
    ) {
        let item = self.evidence.attachments.iter().find(|a| &a.id == id);
        let present = item
            .and_then(Attachment::digest)
            .is_some_and(|d| digest.is_none_or(|expected| expected == d));
        check(
            issues,
            present,
            "missing_evidence",
            &path,
            "Supply the referenced media with matching bytes.",
        );
        check(
            issues,
            !blind || item.is_none_or(|a| a.blind_safe),
            "unsafe_blind_evidence",
            path,
            "Use blind-safe evidence.",
        );
    }
}

impl ClarificationQuestion {
    pub fn answer_issues(&self, answers: &[MarkAnswer]) -> Issues {
        let mut issues = vec![];
        let mut numbers = HashSet::new();
        for (i, answer) in answers.iter().enumerate() {
            let sent = self
                .marks
                .iter()
                .flatten()
                .any(|mark| mark.number == answer.number);
            check(
                &mut issues,
                sent,
                "unknown_mark",
                format!("/markAnswers/{i}/number"),
                "Answer a mark number that this question sent.",
            );
            check(
                &mut issues,
                answer.number > 0 && numbers.insert(answer.number),
                "invalid_mark_answer",
                format!("/markAnswers/{i}/number"),
                "Answer each mark once, by its number.",
            );
            check(
                &mut issues,
                !answer.text.trim().is_empty(),
                "invalid_mark_answer",
                format!("/markAnswers/{i}/text"),
                "Say what you did for the mark.",
            );
        }
        issues
    }
}

impl ComparisonManifest {
    fn image_ids(&self) -> impl Iterator<Item = &AttachmentId> {
        self.pairs
            .iter()
            .flat_map(|p| [&p.before_attachment_id, &p.after_attachment_id])
            .flatten()
    }
}

impl Attachment {
    pub(crate) fn digest(&self) -> Option<&ContentDigest> {
        match &self.availability {
            Availability::Present(media) => Some(&media.digest),
            Availability::Missing(_) => None,
        }
    }
}

pub(crate) fn valid_app_link(url: &str) -> bool {
    let Some((scheme, rest)) = url.split_once("://") else {
        return false;
    };
    if !["https", "itms-beta"]
        .iter()
        .any(|s| scheme.eq_ignore_ascii_case(s))
    {
        return false;
    }
    valid_address(rest)
}

fn valid_address(rest: &str) -> bool {
    let mut bytes = rest.bytes();
    while let Some(byte) = bytes.next() {
        match byte {
            b'%' => {
                if !(0..2).all(|_| bytes.next().is_some_and(|b| b.is_ascii_hexdigit())) {
                    return false;
                }
            }
            b'\\' | b'<' | b'>' | b'"' | b'{' | b'}' | b'|' | b'^' | b'`' => return false,
            _ if !byte.is_ascii_graphic() => return false,
            _ => {}
        }
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    if authority.contains('@') {
        return false;
    }
    let host = match authority.rsplit_once(':') {
        Some((host, port)) if !authority.ends_with(']') => {
            if !port.bytes().all(|b| b.is_ascii_digit()) || port.parse::<u16>().is_err() {
                return false;
            }
            host
        }
        _ => authority,
    };
    if let Some(ip) = host.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        return ip.parse::<std::net::Ipv6Addr>().is_ok();
    }
    !host.is_empty() && !host.contains([':', '[', ']'])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn example(raw: &str) -> Value {
        serde_json::from_str(raw).unwrap()
    }

    #[test]
    fn mark_decisions() {
        let mut raw = example(include_str!(
            "../../../skills/meatbox/references/examples/visual_comparison.json"
        ));
        let images = raw["evidence"]["attachments"].as_array_mut().unwrap();
        let after = images[1]["availability"]["digest"].clone();
        for (id, media_type) in [("before", "image/png"), ("clip", "video/mp4")] {
            let mut image = images[0].clone();
            image["id"] = json!(id);
            image["mediaType"] = json!(media_type);
            images.push(image);
        }
        let mut missing = images[0].clone();
        missing["id"] = json!("missing");
        missing["availability"] = json!({"kind":"missing","reason":"Not captured"});
        images.push(missing);
        let digest = images[0]["availability"]["digest"].clone();
        raw["interaction"]["comparisonManifest"] = json!({"pairs":[
            {"id":"one","name":"One","beforeAttachmentId":"before","afterAttachmentId":"b",
                "isException":false},
            {"id":"two","name":"Two","beforeAttachmentId":"clip","afterAttachmentId":"missing",
                "isException":false},
            {"id":"three","name":"Three","afterAttachmentId":"gone","isException":false}
        ]});
        let card: DecisionRequest = serde_json::from_value(raw).unwrap();
        let study: DecisionRequest = serde_json::from_value(example(include_str!(
            "../../../skills/meatbox/references/examples/blinded_study.json"
        )))
        .unwrap();
        assert!(study.blind());

        let spot = |number: u32, id: &str, digest: &Value, note: &str| {
            json!({"number":number,"attachmentId":id,"attachmentDigest":digest,
                "point":{"x":0.5,"y":0.25},"note":note})
        };
        let mut area = spot(2, "b", &after, "Narrow this");
        area.as_object_mut().unwrap().remove("point");
        area["box"] = json!({"x":0.5,"y":0.5,"width":0.5,"height":0.25});
        let first = spot(1, "before", &digest, "Keep this");
        for (request, marks, want) in [
            (&card, json!([first, area]), vec![]),
            (
                &card,
                json!([spot(1, "a", &digest, "n")]),
                vec![("invalid_mark", "/marks/0/attachmentId")],
            ),
            (
                &card,
                json!([first, spot(2, "unknown", &digest, "n")]),
                vec![("invalid_mark", "/marks/1/attachmentId")],
            ),
            (
                &card,
                json!([spot(1, "gone", &digest, "n")]),
                vec![("invalid_mark", "/marks/0/attachmentId")],
            ),
            (
                &card,
                json!([spot(1, "clip", &digest, "n")]),
                vec![("invalid_mark", "/marks/0/attachmentId")],
            ),
            (
                &card,
                json!([spot(1, "missing", &digest, "n")]),
                vec![("outdated_image", "/marks/0/attachmentDigest")],
            ),
            (
                &card,
                json!([spot(1, "b", &digest, "n")]),
                vec![("outdated_image", "/marks/0/attachmentDigest")],
            ),
            (
                &card,
                json!([spot(1, "b", &after, " \n")]),
                vec![("invalid_mark", "/marks/0/note")],
            ),
            (
                &card,
                json!([spot(0, "b", &after, "n")]),
                vec![("invalid_mark", "/marks/0/number")],
            ),
            (
                &card,
                json!([first, first]),
                vec![("invalid_mark", "/marks/1/number")],
            ),
            (&study, json!([first]), vec![("invalid_mark", "/marks")]),
        ] {
            let decoded: Vec<ImageMark> = decode_write(&marks).unwrap();
            let issues = request.mark_issues(&decoded);
            let found: Vec<_> = issues.iter().map(|i| (i.code, i.path.as_str())).collect();
            assert_eq!(found, want, "{marks}");
        }

        let question = |marks| ClarificationQuestion {
            request_id: card.identity.request_id.clone(),
            base_revision: 1,
            text: String::new(),
            marks,
        };
        let sent = question(Some(decode_write(&json!([first, area])).unwrap()));
        let unmarked = question(None);
        let reply = |number: u32, text: &str| json!({"number":number,"text":text});
        let number = "/markAnswers/0/number";
        for (question, answers, want) in [
            (&sent, json!([reply(1, "Done"), reply(2, "Done")]), vec![]),
            (&sent, json!([reply(2, "Done")]), vec![]),
            (&sent, json!([]), vec![]),
            (
                &sent,
                json!([reply(9, "n")]),
                vec![("unknown_mark", number)],
            ),
            (&unmarked, json!([]), vec![]),
            (
                &unmarked,
                json!([reply(1, "n")]),
                vec![("unknown_mark", number)],
            ),
            (
                &sent,
                json!([reply(1, "n"), reply(1, "n")]),
                vec![("invalid_mark_answer", "/markAnswers/1/number")],
            ),
            (
                &sent,
                json!([reply(0, "n")]),
                vec![("unknown_mark", number), ("invalid_mark_answer", number)],
            ),
            (
                &sent,
                json!([reply(1, " \n")]),
                vec![("invalid_mark_answer", "/markAnswers/0/text")],
            ),
        ] {
            let decoded: Vec<MarkAnswer> = decode_write(&answers).unwrap();
            let issues = question.answer_issues(&decoded);
            let found: Vec<_> = issues.iter().map(|i| (i.code, i.path.as_str())).collect();
            assert_eq!(found, want, "{answers}");
        }
    }
}
