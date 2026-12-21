use meatbox_core::{decode_write, Availability, DecisionRequest};
use sha2::{Digest, Sha256};
use std::{collections::BTreeSet, fs, path::Path};

#[test]
fn skill_examples_match_the_contract() {
    let dir =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../skills/meatbox/references/examples");
    let mut kinds = BTreeSet::new();
    let mut names = BTreeSet::new();
    for entry in fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().is_none_or(|ext| ext != "json") {
            continue;
        }
        let raw = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        let request: DecisionRequest =
            decode_write(&raw).unwrap_or_else(|issues| panic!("{}: {issues:?}", path.display()));
        let issues = meatbox_core::validate_publish(&raw, request.revision.updated_at);
        if raw["interaction"]["kind"] == "artifact" {
            assert!(request.conversation_link().is_none());
        }
        assert!(issues.is_empty(), "{}: {issues:?}", path.display());
        assert_eq!(request.quality_warnings(), vec![], "{}", path.display());
        kinds.insert(raw["interaction"]["kind"].as_str().unwrap().to_owned());
        names.insert(path.file_stem().unwrap().to_str().unwrap().to_owned());
        for attachment in request.evidence.attachments {
            let Availability::Present(media) = attachment.availability else {
                continue;
            };
            let bytes = fs::read(dir.join(format!("{}.svg", attachment.id.as_str()))).unwrap();
            assert_eq!(bytes.len() as u64, media.byte_size);
            let hex = media.digest.as_str().strip_prefix("sha256:").unwrap();
            for (i, byte) in Sha256::digest(bytes).iter().enumerate() {
                assert_eq!(format!("{byte:02x}"), hex[2 * i..2 * i + 2]);
            }
        }
    }
    assert_eq!(kinds.len(), 8);
    for name in [
        "artifact",
        "single_choice",
        "multi_select",
        "approval",
        "permission",
        "visual_comparison",
        "blinded_study",
        "media_review",
        "open_response",
        "ask_back",
        "staged_then_publish",
    ] {
        assert!(names.contains(name), "missing example {name}");
    }
}
