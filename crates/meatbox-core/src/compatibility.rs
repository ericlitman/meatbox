use crate::*;
use serde::{de::Error, Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{Map, Value};

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct UnknownInteraction {
    pub kind: String,
    #[serde(flatten)]
    pub raw_fields: Map<String, Value>,
}
pub type UnknownAnswer = UnknownInteraction;

impl UnknownInteraction {
    pub fn summary(&self) -> Option<&str> {
        self.raw_fields.get("summary")?.as_str()
    }
}

impl<'de> Deserialize<'de> for UnknownInteraction {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let mut raw_fields = Map::deserialize(d)?;
        match raw_fields.remove("kind") {
            Some(Value::String(kind)) => Ok(Self { kind, raw_fields }),
            _ => Err(D::Error::missing_field("kind")),
        }
    }
}

impl<'de> Deserialize<'de> for InteractionSpec {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(d)?;
        match raw.get("kind").and_then(Value::as_str) {
            Some("choice") => serde_json::from_value(raw).map(Self::Choice),
            Some("response") => serde_json::from_value(raw).map(Self::Response),
            Some("artifact") => serde_json::from_value(raw).map(Self::Artifact),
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
#[derive(Debug, Clone, PartialEq)]
pub struct UnsupportedEnvelope {
    pub schema_version: u32,
    pub request_id: Option<String>,
    pub title: Option<String>,
    pub summary: Option<String>,
    pub unsupported_reason: String,
    pub raw: Value,
}

#[derive(Debug, Clone, PartialEq)]
pub enum VersionedEnvelope<T> {
    Supported(T),
    Unsupported(UnsupportedEnvelope),
}
pub type VersionedDecisionRequest = VersionedEnvelope<DecisionRequest>;

impl<'de, T: serde::de::DeserializeOwned> Deserialize<'de> for VersionedEnvelope<T> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(d)?;
        let version = serde_json::from_value::<u32>(raw["schemaVersion"].clone())
            .map_err(D::Error::custom)?;
        match version {
            0 => Err(D::Error::custom("invalid_schema_version")),
            SCHEMA_VERSION => serde_json::from_value(raw)
                .map(Self::Supported)
                .map_err(D::Error::custom),
            _ => {
                let field = |block: &str, key: &str| raw[block][key].as_str().map(str::to_owned);
                Ok(Self::Unsupported(UnsupportedEnvelope {
                    schema_version: version,
                    request_id: field("identity", "requestId"),
                    title: field("presentation", "title"),
                    summary: field("presentation", "summary"),
                    unsupported_reason: version_issue(version).message,
                    raw,
                }))
            }
        }
    }
}
impl<T: Serialize> Serialize for VersionedEnvelope<T> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Supported(t) => t.serialize(s),
            Self::Unsupported(u) => u.raw.serialize(s),
        }
    }
}

fn version_issue(version: u32) -> ValidationIssue {
    ValidationIssue::new(
        "unsupported_schema_version",
        "/schemaVersion",
        format!("Received schema version {version}."),
        "Upgrade the client or publish schema version 1.",
    )
}
impl VersionedDecisionRequest {
    pub fn check_write_support(&self) -> Vec<ValidationIssue> {
        match self {
            Self::Unsupported(u) => vec![version_issue(u.schema_version)],
            Self::Supported(r) => r.check_write_support(),
        }
    }
}
impl DecisionRequest {
    pub fn check_write_support(&self) -> Vec<ValidationIssue> {
        let mut issues = vec![];
        if self.schema_version != SCHEMA_VERSION {
            issues.push(version_issue(self.schema_version));
        }
        for (index, feature) in self.required_features.iter().flatten().enumerate() {
            issues.push(ValidationIssue::new(
                "unsupported_feature",
                format!("/requiredFeatures/{index}"),
                format!("Required feature {feature} is unavailable."),
                "Upgrade to a client supporting this feature.",
            ));
        }
        if let InteractionSpec::Unknown(x) = &self.interaction {
            issues.push(ValidationIssue::new(
                "unsupported_action",
                "/interaction/kind",
                format!("Unknown action {}.", x.kind),
                "Upgrade to a client supporting this action.",
            ));
        }
        issues
    }
}
