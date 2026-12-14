use meatbox_core::*;
use serde_json::{json, Value};
use std::io;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let now = std::env::args()
        .nth(1)
        .ok_or("Pass the UTC validation instant as the first argument.")?
        .parse()?;
    let raw: Value = serde_json::from_reader(io::stdin())?;
    let output = match raw {
        Value::Array(rows) => Value::Array(
            rows.iter()
                .map(|row| roundtrip(row, now))
                .collect::<Result<_, _>>()?,
        ),
        row => roundtrip(&row, now)?,
    };
    println!("{}", canonical_json(&output));
    Ok(())
}

fn roundtrip(raw: &Value, now: Timestamp) -> serde_json::Result<Value> {
    let request = raw.get("request").unwrap_or(raw);
    let envelope: VersionedDecisionRequest = serde_json::from_value(request.clone())?;
    let digest = match &envelope {
        VersionedEnvelope::Supported(value) => canonical_content_digest(value),
        VersionedEnvelope::Unsupported(_) => None,
    };
    let mut output = json!({
        "request": envelope,
        "digest": digest,
        "validation": validate_publish(request, now),
        "writeSupport": envelope.check_write_support()
    });
    if let Some(answers) = raw.get("submissions").and_then(Value::as_array) {
        output["answers"] = Value::Array(
            answers
                .iter()
                .map(|a| json!(validate_answer(request, a, now)))
                .collect(),
        );
        output["submissions"] = json!(serde_json::from_value::<Vec<AnswerSubmission>>(
            raw["submissions"].clone()
        )?);
    }
    Ok(output)
}
