use crate::*;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

pub fn canonical_json(value: &Value) -> String {
    match value {
        Value::Object(map) => {
            let mut pairs = map.iter().collect::<Vec<_>>();
            pairs.sort_unstable_by_key(|(key, _)| *key);
            let fields = pairs
                .into_iter()
                .map(|(key, v)| format!("{}:{}", json!(key), canonical_json(v)))
                .collect::<Vec<_>>();
            format!("{{{}}}", fields.join(","))
        }
        Value::Array(items) => format!(
            "[{}]",
            items
                .iter()
                .map(canonical_json)
                .collect::<Vec<_>>()
                .join(",")
        ),
        _ => value.to_string(),
    }
}
pub fn canonical_digest(value: &Value) -> ContentDigest {
    use std::fmt::Write;
    let mut digest = String::from("sha256:");
    for byte in Sha256::digest(canonical_json(value)) {
        write!(digest, "{byte:02x}").unwrap();
    }
    digest.parse().unwrap()
}
pub fn canonical_content_digest(r: &DecisionRequest) -> Option<ContentDigest> {
    if matches!(r.interaction, InteractionSpec::Unknown(_)) {
        return None;
    }
    let mut presentation = json!(r.presentation);
    let copy = presentation.as_object_mut().unwrap();
    copy.remove("projectDisplay");
    copy.remove("provenance");
    copy.remove("threadUrl");
    if copy.get("sources") == Some(&json!([])) {
        copy.remove("sources");
    }
    let evidence = r
        .evidence
        .attachments
        .iter()
        .map(|a| {
            let mut item = json!({"id":a.id,"availability":a.availability});
            if let Some(brief) = &a.web_brief {
                item["webBrief"] = json!(brief);
            }
            if let Some(id) = &a.transcript_attachment_id {
                item["transcriptAttachmentId"] = json!(id);
            }
            item
        })
        .collect::<Vec<_>>();
    let mut content = json!({
        "workspaceId": r.identity.workspace_id,
        "projectId": r.identity.project_id,
        "conversationId": r.identity.conversation_id,
        "authority": r.authority,
        "presentation": presentation,
        "interaction": r.interaction,
        "evidence": evidence
    });
    if let (InteractionSpec::Choice(spec), Some(count)) =
        (&r.interaction, r.evidence.declared_item_count)
    {
        if spec.comparison_manifest.is_some() {
            content["declaredItemCount"] = json!(count);
        }
    }
    Some(canonical_digest(&content))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn independent_of_insertion_order() {
        let first = json!({"α":1,"a":{"x":2,"b":3}});
        let second = json!({"a":{"b":3,"x":2},"α":1});
        assert_eq!(canonical_json(&first), canonical_json(&second));
        assert_eq!(canonical_digest(&first), canonical_digest(&second));
    }
}
