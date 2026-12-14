use crate::Rejected;
use meatbox_core::{canonical_digest, ContentDigest, MoneyAmount, ProjectId, Timestamp};
use serde::{Deserialize, Serialize};
use serde_json::json;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ExecutorBatchManifest {
    pub executor_id: String,
    pub project_id: ProjectId,
    pub batch_id: String,
    pub batch_revision: u32,
    pub payer: String,
    pub vendor: String,
    pub action: String,
    pub unit: String,
    pub quantity: u32,
    pub immutable_inputs: Vec<ContentDigest>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub per_item_cap: Option<MoneyAmount>,
    pub total_cap: MoneyAmount,
    pub fees_included: bool,
    pub max_retries: u32,
    pub refusal_outcome: String,
    pub expires_at: Timestamp,
}

impl ExecutorBatchManifest {
    pub fn batch_digest(&self) -> ContentDigest {
        canonical_digest(&json!(self))
    }

    pub fn validate(&self) -> Result<(), Rejected> {
        let required = [
            &self.executor_id,
            &self.batch_id,
            &self.payer,
            &self.vendor,
            &self.action,
            &self.unit,
            &self.refusal_outcome,
        ];
        let total = self.total_cap.amount;
        let item_cap_fits = self.per_item_cap.as_ref().is_none_or(|cap| {
            let item = cap.amount;
            let product = i128::from(item.unscaled()) * i128::from(self.quantity);
            let left = format!("{}{}", total.unscaled(), "0".repeat(item.scale().into()));
            let right = format!("{}{}", product, "0".repeat(total.scale().into()));
            self.total_cap.currency == cap.currency
                && product >= 0
                && (total.unscaled() == 0
                    || (product != 0 && (left.len(), left) <= (right.len(), right)))
        });
        if required.iter().any(|s| s.trim().is_empty())
            || self.quantity == 0
            || self.immutable_inputs.len() != self.quantity as usize
            || total.unscaled() < 0
            || !item_cap_fits
        {
            return Err(Rejected::InvalidManifest);
        }
        Ok(())
    }

    pub fn validate_sample(&self, parent: &Self) -> Result<(), Rejected> {
        if self.batch_id == parent.batch_id || self.batch_digest() == parent.batch_digest() {
            return Err(Rejected::InvalidManifest);
        }
        self.validate()
    }
}
