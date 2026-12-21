use crate::*;

impl RequestState {
    pub fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Answered
                | Self::Cancelled
                | Self::Expired
                | Self::Superseded
                | Self::HandledElsewhere
        )
    }
}
impl TerminalOutcome {
    pub fn state(&self) -> RequestState {
        match self {
            Self::Answered(_) => RequestState::Answered,
            Self::Cancelled => RequestState::Cancelled,
            Self::Expired => RequestState::Expired,
            Self::Superseded => RequestState::Superseded,
            Self::HandledElsewhere => RequestState::HandledElsewhere,
        }
    }
}
impl EventEnvelope {
    pub fn acknowledge(&mut self, ack: &EventAcknowledgement) -> Result<(), ValidationIssue> {
        if ack.owner_consumer_id != self.owner_consumer_id
            || ack.conversation_id != self.conversation_id
        {
            return Err(ValidationIssue::new(
                "consumer_ownership_mismatch",
                "/ownerConsumerId",
                "Receipt belongs to a different consumer or conversation.",
                "Use the original conversation and consumer.",
            ));
        }
        if ack.event_id != self.event_id {
            return Err(ValidationIssue::new(
                "event_mismatch",
                "/eventId",
                "Receipt names a different event.",
                "Echo the original event ID.",
            ));
        }
        if self.delivery != DeliveryState::Retired {
            self.delivery = DeliveryState::Acknowledged;
        }
        Ok(())
    }
}
impl ItemDraft {
    pub fn is_stale(&self, against: &ContentDigest) -> bool {
        self.attachment_digest != *against
    }
}
impl DecisionRequest {
    pub(crate) fn base_issues(&self, id: &RequestId, base: u32) -> Issues {
        let mut issues = vec![];
        check(
            &mut issues,
            id == &self.identity.request_id,
            "request_mismatch",
            "/requestId",
            "Use the original request ID.",
        );
        check(
            &mut issues,
            base == self.revision.revision,
            "stale_revision",
            "/baseRevision",
            "Reload the current revision.",
        );
        issues
    }

    fn update_issues(&self, id: &RequestId, base: u32) -> Issues {
        let mut issues = self.check_write_support();
        issues.extend(self.base_issues(id, base));
        check(
            &mut issues,
            !self.revision.state.is_terminal(),
            "already_terminal",
            "/revision/state",
            "Create a new request.",
        );
        issues
    }

    pub fn revise(&mut self, update: RevisionUpdate, now: Timestamp) -> Result<(), Issues> {
        let mut issues = self.update_issues(&update.request_id, update.base_revision);
        let mut next = update.replacement;
        check(
            &mut issues,
            self.identity == next.identity
                && update.base_revision.checked_add(1) == Some(next.revision.revision)
                && !next.revision.state.is_terminal(),
            "invalid_revision",
            "/replacement",
            "Keep the identity and advance one nonterminal revision.",
        );
        if next.presentation.thread_url.is_none() {
            next.presentation
                .thread_url
                .clone_from(&self.presentation.thread_url);
        }
        issues.extend(next.validate(now));
        if !issues.is_empty() {
            return Err(issues);
        }
        *self = next;
        Ok(())
    }

    pub fn cancel(&mut self, command: &CancellationRequest, now: Timestamp) -> Result<(), Issues> {
        let issues = self.update_issues(&command.request_id, command.base_revision);
        if !issues.is_empty() {
            return Err(issues);
        }
        self.revision.state = RequestState::Cancelled;
        self.revision.updated_at = now;
        self.outcome = Some(TerminalOutcome::Cancelled);
        Ok(())
    }

    pub fn correct(
        &mut self,
        correction: AnswerCorrection,
        event_id: EventId,
        prior_event_ids: &[EventId],
        now: Timestamp,
    ) -> Result<EventEnvelope, Issues> {
        if matches!(self.interaction, InteractionSpec::Permission(_)) {
            return Err(vec![ValidationIssue::new(
                "permission_not_correctable",
                "/interaction",
                "Grants cannot be corrected.",
                "Request fresh permission.",
            )]);
        }
        let mut issues = self.validate(now);
        check(
            &mut issues,
            matches!(
                &self.outcome,
                Some(TerminalOutcome::Answered(record))
                    if record.event_id == correction.supersedes_event_id
                        && event_id != record.event_id
                        && !prior_event_ids.contains(&event_id)
            ),
            "correction_conflict",
            "/supersedesEventId",
            "Supersede the current answer with a new event.",
        );
        issues.extend(self.answer_issues(&correction.submission, now));
        if !issues.is_empty() {
            return Err(issues);
        }
        let record = Box::new(AnswerRecord {
            event_id: event_id.clone(),
            answered_at: now,
            submission: correction.submission,
        });
        self.outcome = Some(TerminalOutcome::Answered(record.clone()));
        self.revision.updated_at = now;
        Ok(EventEnvelope {
            event_id,
            owner_consumer_id: self.return_route.owner_consumer_id.clone(),
            conversation_id: self.identity.conversation_id.clone(),
            supersedes_event_id: Some(correction.supersedes_event_id),
            delivery: DeliveryState::Saved,
            payload: EventPayload::Answer(record),
        })
    }
}
