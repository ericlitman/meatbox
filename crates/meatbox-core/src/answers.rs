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
        let ok = match (&self.interaction, &s.answer) {
            (I::Choice(c), A::Choice(a)) => {
                let selected = match (&a.selected_choice_id, &a.custom_response) {
                    (Some(id), None) => c.choices.iter().any(|x| x.id == *id),
                    (None, Some(text)) => c.allow_custom_response && !text.trim().is_empty(),
                    _ => false,
                };
                selected
                    && distinct(a.scopes.iter())
                    && a.scopes.iter().all(|v| c.optional_scopes.contains(v))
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
            (I::Rank(c), A::Rank(a)) => c.accepts(&a.result),
            (I::Rate(c), A::Rate(a)) => c.accepts(&a.result),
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
                        Evaluation::Broken(x) => {
                            self.permitted_exceptions.iter().any(|e| e == "broken")
                                && !x.reason.trim().is_empty()
                        }
                        Evaluation::Rated(x) => {
                            self.scale.iter().any(|score| score.id == x.value_id)
                        }
                    }
            })
    }
}
