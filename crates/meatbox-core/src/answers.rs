use crate::*;
use serde_json::Value;

pub fn validate_answer(request: &Value, submission: &Value, now: Timestamp) -> Issues {
    let mut issues = vec![];
    if let Some(request) = inspect_request(request, now, &mut issues) {
        if let Some(answer) = inspect_write::<AnswerSubmission>(submission, &mut issues) {
            issues.extend(request.submission_issues(&answer, now));
        }
    }
    issues
}

impl DecisionRequest {
    pub(crate) fn submission_issues(&self, s: &AnswerSubmission, now: Timestamp) -> Issues {
        let mut issues = self.answer_issues(s, now);
        check(
            &mut issues,
            self.revision.state == RequestState::Open,
            if self.revision.state.is_terminal() {
                "already_terminal"
            } else {
                "not_open"
            },
            "/revision/state",
            "Answer an open request.",
        );
        issues
    }

    pub(crate) fn answer_issues(&self, s: &AnswerSubmission, now: Timestamp) -> Issues {
        use AnswerPayload as A;
        use InteractionSpec as I;
        let mut issues = self.base_issues(&s.request_id, s.base_revision);
        if self.revision.state.is_terminal() {
            check(
                &mut issues,
                self.revision.expires_at.is_none_or(|t| now < t),
                "expired",
                "/revision/expiresAt",
                "Answer before expiry.",
            );
        }
        let mut digests = std::collections::HashSet::new();
        check(
            &mut issues,
            s.answer
                .attachments()
                .iter()
                .all(|a| a.valid() && digests.insert(&a.digest)),
            "invalid_attachment",
            "/answer/attachments",
            "Supply distinct files with safe names and types, each at most 100 MiB.",
        );
        let ok = match (&self.interaction, &s.answer) {
            (I::Choice(c), A::Choice(a)) => {
                let choice = c
                    .choices
                    .iter()
                    .find(|x| Some(&x.id) == a.selected_choice_id.as_ref());
                if let Some(manifest) = &c.comparison_manifest {
                    check(
                        &mut issues,
                        choice.and_then(|x| x.requires_full_coverage) != Some(true)
                            || manifest.complete(&self.evidence),
                        "incomplete_baseline",
                        "/interaction/comparisonManifest/pairs",
                        "Supply both attachments for every declared pair before approval.",
                    );
                }
                let has_note = a.note.as_ref().is_some_and(|text| !text.trim().is_empty());
                check(
                    &mut issues,
                    c.note_required != Some(true) || a.selected_choice_id.is_none() || has_note,
                    "note_required",
                    "/answer/note",
                    "Include a note with the selected choice.",
                );
                let selected = match (&a.selected_choice_id, &a.custom_response) {
                    (Some(_), None) => choice.is_some(),
                    (None, Some(text)) => {
                        c.allow_custom_response && !text.trim().is_empty() && a.note.is_none()
                    }
                    _ => false,
                };
                selected
                    && (a.note.is_none() || has_note || c.note_required == Some(true))
                    && distinct(a.scopes.iter())
                    && a.scopes.iter().all(|v| c.optional_scopes.contains(v))
                    && c.accepts_annotations(a, &self.evidence)
            }
            (I::Response(c), A::Response(a)) => {
                !a.text.trim().is_empty() && (!a.wrap_up || c.allow_wrap_up == Some(true))
            }
            (I::Permission(c), A::Permission(a)) => {
                if let GrantDecision::Approve(e) = &a.decision {
                    check(
                        &mut issues,
                        e.batch_id == c.batch_id
                            && e.batch_revision == c.batch_revision
                            && e.batch_digest == c.batch_digest
                            && e.total_cap == c.total_cap
                            && e.total_cap.amount.scale() == c.total_cap.amount.scale()
                            && self.revision.expires_at == Some(e.expires_at),
                        "grant_mismatch",
                        "/answer/decision",
                        "Echo the verified batch, exact cap and expiry.",
                    );
                }
                true
            }
            (I::Subset(c), A::Subset(a)) => {
                distinct(a.selected_item_ids.iter())
                    && a.selected_item_ids
                        .iter()
                        .all(|v| c.items.iter().any(|x| &x.id == v))
            }
            (I::Rank(c), A::Rank(a)) => {
                c.accepts(&a.result)
                    && valid_notes(&a.item_notes, c.sets.iter().flat_map(|s| &s.variants))
            }
            (I::Rate(c), A::Rate(a)) => {
                c.accepts(&a.result) && valid_notes(&a.item_notes, c.items.iter())
            }
            (I::BuildCheck(c), A::BuildCheck(a)) => {
                if a.disposition == Disposition::Approved {
                    check(
                        &mut issues,
                        a.observed_build == c.required_build,
                        "build_mismatch",
                        "/answer/observedBuild",
                        "Check the required build.",
                    );
                    check(
                        &mut issues,
                        a.checks.iter().all(|x| x.result == CheckStatus::Pass),
                        "failed_check",
                        "/answer/checks",
                        "Pass every check before approving.",
                    );
                }
                a.checks.len() == c.checks.len()
                    && distinct(a.checks.iter().map(|x| &x.id))
                    && a.checks
                        .iter()
                        .all(|v| c.checks.iter().any(|x| x.id == v.id))
            }
            (I::Unknown(_), _) => true,
            _ => {
                check(
                    &mut issues,
                    false,
                    "answer_kind_mismatch",
                    "/answer/kind",
                    "Use the matching answer kind. Artifacts cannot be answered.",
                );
                true
            }
        };
        check(
            &mut issues,
            ok,
            "invalid_answer",
            "/answer",
            "Use only the options and completion rules in this revision.",
        );
        issues
    }
}

impl ComparisonManifest {
    fn complete(&self, evidence: &Evidence) -> bool {
        let present = |id: &Option<AttachmentId>| {
            id.as_ref().is_some_and(|id| {
                evidence
                    .attachments
                    .iter()
                    .any(|a| &a.id == id && a.digest().is_some())
            })
        };
        evidence
            .declared_item_count
            .is_none_or(|n| n as usize == self.pairs.len())
            && self.pairs.iter().all(|pair| {
                present(&pair.before_attachment_id) && present(&pair.after_attachment_id)
            })
    }
}

impl ChoiceSpec {
    fn accepts_annotations(&self, answer: &ChoiceAnswer, evidence: &Evidence) -> bool {
        let candidate = |id: &str| self.choices.iter().find(|c| c.id == id);
        let matches = |id: &AttachmentId, digest: &ContentDigest| {
            evidence
                .attachments
                .iter()
                .any(|a| &a.id == id && a.digest() == Some(digest))
        };
        let flags = answer.flagged_pair_ids.as_deref().unwrap_or_default();
        distinct(flags.iter())
            && flags.iter().all(|id| {
                self.comparison_manifest
                    .as_ref()
                    .is_some_and(|m| m.pairs.iter().any(|p| &p.id == id))
            })
            && answer.pins.iter().flatten().all(|pin| {
                candidate(&pin.candidate_id)
                    .is_some_and(|c| c.attachment_ids.contains(&pin.attachment_id))
                    && matches(&pin.attachment_id, &pin.attachment_digest)
                    && pin.note.as_ref().is_none_or(|s| !s.trim().is_empty())
            })
            && answer.candidate_notes.iter().flatten().all(|note| {
                !note.text.trim().is_empty()
                    && candidate(&note.candidate_id).is_some_and(|c| {
                        c.attachment_ids
                            .iter()
                            .any(|id| matches(id, &note.attachment_digest))
                    })
            })
    }
}

fn valid_notes<'a>(
    notes: &Option<Vec<MediaItemNote>>,
    items: impl Iterator<Item = &'a StudyItem> + Clone,
) -> bool {
    notes.iter().flatten().all(|note| {
        !note.text.trim().is_empty()
            && items.clone().any(|item| {
                item.id == note.item_id && item.attachment_digest == note.attachment_digest
            })
    })
}

impl BrokenItem {
    fn allowed(&self, exceptions: &[String]) -> bool {
        exceptions.iter().any(|e| e == "broken") && !self.reason.trim().is_empty()
    }
}

impl RankSpec {
    fn accepts(&self, result: &RankingResult) -> bool {
        let rankings = match result {
            RankingResult::Complete(r) if r.rankings.len() == self.sets.len() => &r.rankings,
            RankingResult::EarlyStop(r)
                if self.completion == Completion::AllowEarlyStop
                    && !r.feedback.trim().is_empty() =>
            {
                &r.observations
            }
            _ => return false,
        };
        distinct(rankings.iter().map(|r| &r.set_id))
            && rankings.iter().all(|r| {
                self.sets
                    .iter()
                    .find(|set| set.id == r.set_id)
                    .is_some_and(|set| match &r.preference {
                        Preference::NoPreference => self.allow_no_preference,
                        Preference::Broken(x) => x.allowed(&self.permitted_exceptions),
                        Preference::Ordered(o) => {
                            o.variant_ids.len() == set.variants.len()
                                && distinct(o.variant_ids.iter())
                                && o.variant_ids
                                    .iter()
                                    .all(|id| set.variants.iter().any(|v| v.id == *id))
                        }
                    })
            })
    }
}
impl RateSpec {
    fn accepts(&self, result: &RatingResult) -> bool {
        let ratings = match result {
            RatingResult::Complete(r)
                if self.completion != Completion::All || r.ratings.len() == self.items.len() =>
            {
                &r.ratings
            }
            RatingResult::EarlyStop(r)
                if self.completion == Completion::AllowEarlyStop
                    && !r.feedback.trim().is_empty() =>
            {
                &r.observations
            }
            _ => return false,
        };
        distinct(ratings.iter().map(|r| &r.item_id))
            && ratings.iter().all(|r| {
                self.items.iter().any(|item| item.id == r.item_id)
                    && match &r.evaluation {
                        Evaluation::SkippedNegative => self.allow_negative_skip,
                        Evaluation::Broken(x) => x.allowed(&self.permitted_exceptions),
                        Evaluation::Rated(x) => {
                            self.scale.iter().any(|score| score.id == x.value_id)
                        }
                    }
            })
    }
}
