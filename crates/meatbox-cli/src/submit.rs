use super::*;
use meatbox_core::routing::Directory;
use meatbox_core::{self as core, DecisionRequest, Timestamp, Transport};
use meatbox_core::{
    comparisons::{ComparisonSource, ResolveError, ResolvedImage},
    html_brief::inspect_html_brief,
    AuthoringDiagnostics, QualityWarning,
};
use meatbox_harness::{
    HarnessAdapter, StandaloneHarnessAdapter, T3HarnessAdapter, T3WorkflowHarnessAdapter,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs,
    io::{self, Read, Seek, Write},
    os::unix::fs::DirBuilderExt,
    path::Path,
};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

#[derive(Subcommand)]
pub enum Command {
    #[command(
        about = "Print an example record",
        after_help = "meatbox example single_choice"
    )]
    Example {
        #[arg(help = "Example family or interaction kind")]
        kind: String,
    },
    #[command(
        about = "Validate a request locally and hash attachments",
        after_help = concat!(
            "meatbox check --file request.json -p demo\n",
            "Use path on an attachment for a local file relative to the manifest. Use - for stdin.",
        )
    )]
    Check {
        #[arg(long)]
        #[arg(help = "Read a JSON manifest or full record from a file or - for stdin")]
        file: PathBuf,
        #[command(flatten)]
        target: ProjectArgs,
        #[command(flatten)]
        authoring: Authoring,
        #[arg(long, help = "Send local HTML as plain text source")]
        html_source: bool,
        #[arg(long, help = "Validate at this UTC timestamp")]
        now: Option<Timestamp>,
        #[arg(
            long,
            value_name = "URL",
            help = "Link to the originating conversation"
        )]
        thread_url: Option<core::ThreadUrl>,
    },
    #[command(
        about = "Request a decision or open response",
        after_help = concat!(
            "meatbox ask -p demo --thread-url <URL> --question 'Which build?' ",
            "--choice a:Alpha --choice b:Beta\n",
            "meatbox ask --file - --idempotency-key release",
        )
    )]
    Ask {
        #[command(flatten)]
        input: Input,
        #[arg(long, required_unless_present = "file", conflicts_with = "file")]
        #[arg(help = "Ask this question")]
        question: Option<String>,
        #[arg(long, visible_alias = "option", conflicts_with = "file")]
        #[arg(
            value_name = "ID:LABEL[:EFFECT]",
            help = "Repeat for each option. Effect defaults to label"
        )]
        choice: Vec<String>,
        #[arg(long, requires = "choice", value_name = "ID")]
        #[arg(help = "Recommend one choice")]
        recommend: Option<String>,
        #[arg(long, requires = "choice", value_name = "ID")]
        #[arg(help = "Offer an optional scope (repeatable)")]
        scope: Vec<String>,
        #[command(flatten)]
        consequences: Consequences,
        #[arg(
            long,
            requires = "choice",
            help = "Require a note with the selected choice"
        )]
        note_required: bool,
        #[arg(long, conflicts_with = "file", hide = true)]
        what_waits: Option<String>,
    },
    #[command(
        about = "Share an informational artifact without requesting an answer",
        after_help = "meatbox ready --title Report --summary 'Build complete' --attach report.txt"
    )]
    Ready {
        #[command(flatten)]
        input: Input,
    },
    #[command(
        about = "Request a bounded grant with an explicit project and expiry",
        after_help = concat!(
            "meatbox request-permission -p demo --explicit-project --file permission.json\n",
            "Use USD:2.00 for a cap and sha256:<hex> for each input digest and the executor ",
            "batch manifest digest. Fees are included and retries are disabled.",
        )
    )]
    RequestPermission {
        #[command(flatten)]
        input: Input,
        #[command(flatten)]
        grant: Permission,
        #[command(flatten)]
        consequences: Consequences,
    },
}

#[derive(Args)]
pub struct ProjectArgs {
    #[arg(short, long)]
    #[arg(help = "Set the project by slug, alias or ID, overriding the manifest")]
    project: Option<String>,
    #[arg(long,num_args=0..=1,default_missing_value="")]
    #[arg(help = "Confirm the selected project or specify its name")]
    explicit_project: Option<String>,
}

impl ProjectArgs {
    fn names<'a>(&'a self, data: &'a Value) -> (Option<&'a str>, Option<&'a str>) {
        let explicit = self.explicit_project.as_deref().filter(|v| !v.is_empty());
        if self.project.is_some() || explicit.is_some() {
            (explicit, self.project.as_deref())
        } else {
            (data["explicitProject"].as_str(), data["project"].as_str())
        }
    }

    fn confirmed(&self, data: &Value, selects: impl Fn(&str) -> bool) -> bool {
        if self.explicit_project.is_some() {
            return true;
        }
        let named = data["explicitProject"]
            .as_str()
            .or(data["project"].as_str());
        (data["explicitProject"].is_string() || data["explicitProjectConfirmed"] == true)
            && named.is_some_and(selects)
    }
}

fn manifest_key(data: &Value) -> Result<Option<core::IdempotencyKey>> {
    data.get("idempotencyKey")
        .map(|key| {
            key.as_str()
                .ok_or_else(|| invalid("idempotencyKey must be a string"))?
                .parse()
                .map_err(invalid)
        })
        .transpose()
}

#[derive(Args)]
pub struct Consequences {
    #[arg(
        long,
        conflicts_with = "file",
        help = "Explain the risk of a wrong decision"
    )]
    if_wrong: Option<String>,
    #[arg(
        long,
        conflicts_with = "file",
        help = "Explain how to undo the decision"
    )]
    to_undo: Option<String>,
}

impl Consequences {
    fn apply(self, data: &mut Value) {
        if let Some(text) = self.if_wrong {
            data["presentation"]["ifWrong"] = json!(text);
        }
        if let Some(text) = self.to_undo {
            data["presentation"]["toUndo"] = json!(text);
        }
    }
}

#[derive(Args, Default, PartialEq)]
pub struct Authoring {
    #[arg(long, help = "Set the opening observation")]
    lead: Option<String>,
    #[arg(long, help = "Set the background for the decision")]
    context: Option<String>,
    #[arg(
        long,
        help = "Append a file after manifest evidence and before briefs (repeatable)"
    )]
    attach: Vec<PathBuf>,
    #[arg(
        long,
        conflicts_with = "html_source",
        help = "Append an HTML brief after all --attach files (repeatable)"
    )]
    brief: Vec<PathBuf>,
    #[arg(
        long,
        help = "Label appended files in order, --attach first then --brief (repeatable)"
    )]
    attach_label: Vec<String>,
    #[arg(
        long,
        help = "Describe appended files in order, --attach first then --brief (repeatable)"
    )]
    attach_description: Vec<String>,
}

#[derive(Args)]
pub struct Input {
    #[arg(long, help = "JSON manifest or - for stdin")]
    file: Option<PathBuf>,
    #[command(flatten)]
    target: ProjectArgs,
    #[arg(long, help = "Set the request title")]
    title: Option<String>,
    #[arg(long, help = "Summarize the request or artifact")]
    summary: Option<String>,
    #[arg(long, help = "Open the originating T3 thread or HTTPS conversation")]
    thread_url: Option<core::ThreadUrl>,
    #[arg(
        long,
        value_name = "LABEL|[TITLE|]URL",
        help = "Link an issue (repeatable)"
    )]
    issue: Vec<String>,
    #[arg(
        long,
        value_name = "LABEL|[TITLE|]URL",
        help = "Link a pull request (repeatable)"
    )]
    pr: Vec<String>,
    #[arg(
        long,
        value_name = "NAME|BEFORE|AFTER|CHANGES",
        help = "Add a before/after image pair (repeatable)"
    )]
    compare: Vec<String>,
    #[command(flatten)]
    authoring: Authoring,
    #[arg(long, help = "Send local HTML as plain text source")]
    html_source: bool,
    #[arg(long, help = "Reuse this key when retrying the same submission")]
    idempotency_key: Option<core::IdempotencyKey>,
    #[arg(long, help = "Save privately until explicitly published")]
    staged: bool,
    #[arg(long, value_name = "SECONDS")]
    #[arg(help = "Expire this many seconds after the first attempt")]
    expires_in: Option<u64>,
    #[arg(long, conflicts_with = "expires_in", value_name = "RFC3339")]
    #[arg(help = "Set an absolute expiry instead of --expires-in")]
    expires_at: Option<String>,
    #[command(flatten)]
    routing: routes::Routing,
}

#[derive(Args)]
pub struct Permission {
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(help = "Name who pays")]
    payer: Option<String>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(value_name = "ID", help = "Name the executor")]
    executor: Option<String>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(value_name = "ID", help = "Identify the batch of actions")]
    batch_id: Option<String>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(value_name = "N", help = "Set the batch revision")]
    batch_revision: Option<u32>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(
        value_name = "DIGEST",
        help = "SHA-256 digest of the executor batch manifest"
    )]
    batch_digest: Option<core::ContentDigest>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(help = "Name who provides the service")]
    vendor: Option<String>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(help = "Describe the exact action to authorize")]
    action: Option<String>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(help = "Number of units to authorize")]
    quantity: Option<u32>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(help = "Name the unit being purchased")]
    unit: Option<String>,
    #[arg(long, conflicts_with = "file")]
    #[arg(help = "Maximum per unit, e.g. USD:3.00")]
    per_item_cap: Option<String>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(help = "Maximum total including fees, e.g. USD:6.00")]
    total_cap: Option<String>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(help = "Describe what happens if refused")]
    refusal_outcome: Option<String>,
    #[arg(long, required_unless_present = "file", conflicts_with = "file")]
    #[arg(help = "SHA-256 digest of an immutable input (repeatable)")]
    input_digest: Vec<core::ContentDigest>,
}

fn money(value: &str) -> Result<Value> {
    let (currency, amount) = value
        .split_once([':', ' '])
        .filter(|(currency, _)| currency.len() == 3)
        .ok_or_else(|| invalid(format!("Use CURRENCY:AMOUNT such as USD:2.00, not {value}")))?;
    Ok(json!({"currency":currency,"amount":amount}))
}

impl Permission {
    fn manifest(self) -> Result<Value> {
        let digest = self
            .batch_digest
            .ok_or_else(|| invalid("Supply --batch-digest"))?;
        let mut spec = json!({"kind":"permission","action":self.action,"payer":self.payer,
            "vendor":self.vendor,
            "quantity":self.quantity,"unit":self.unit,"immutableInputs":self.input_digest,
            "totalCap":money(self.total_cap.as_deref().unwrap_or_default())?,
            "feesIncluded":true,"maxRetries":0,"refusalOutcome":self.refusal_outcome,
            "executorId":self.executor.ok_or_else(|| invalid("Supply --executor"))?,
            "batchRevision":self.batch_revision.ok_or_else(|| invalid("Supply --batch-revision"))?,
            "batchId":self.batch_id.ok_or_else(|| invalid("Supply --batch-id"))?,
            "batchDigest":digest});
        if let Some(cap) = self.per_item_cap {
            spec["perItemCap"] = money(&cap)?;
        }
        let question = format!("Allow {}?", self.action.as_deref().unwrap_or_default());
        Ok(json!({"presentation":{"question":question},"interaction":spec}))
    }
}

fn example(kind: &str) -> Result<Value> {
    let kind = match kind {
        "choice" => "single_choice",
        "subset" => "multi_select",
        "response" => "open_response",
        "buildCheck" => "approval",
        "rate" => "media_review",
        "rank" => "blinded_study",
        v => v,
    };
    let text = match kind {
        "single_choice" => {
            include_str!("../../../skills/meatbox/references/examples/single_choice.json")
        }
        "multi_select" => {
            include_str!("../../../skills/meatbox/references/examples/multi_select.json")
        }
        "approval" => include_str!("../../../skills/meatbox/references/examples/approval.json"),
        "permission" => include_str!("../../../skills/meatbox/references/examples/permission.json"),
        "visual_comparison" => {
            include_str!("../../../skills/meatbox/references/examples/visual_comparison.json")
        }
        "before_after" | "comparisons" => {
            include_str!("../../../skills/meatbox/references/examples/create/before_after.json")
        }
        "blinded_study" => {
            include_str!("../../../skills/meatbox/references/examples/blinded_study.json")
        }
        "media_review" => {
            include_str!("../../../skills/meatbox/references/examples/media_review.json")
        }
        "open_response" => {
            include_str!("../../../skills/meatbox/references/examples/open_response.json")
        }
        "artifact" => include_str!("../../../skills/meatbox/references/examples/artifact.json"),
        "ask_back" => include_str!("../../../skills/meatbox/references/examples/ask_back.json"),
        "staged_then_publish" => {
            include_str!("../../../skills/meatbox/references/examples/staged_then_publish.json")
        }
        _ => {
            return Err(invalid(
                "Choose one of: single_choice multi_select approval permission \
                 visual_comparison before_after comparisons blinded_study media_review open_response \
                 artifact ask_back staged_then_publish",
            ))
        }
    };
    Ok(serde_json::from_str(text)?)
}

pub fn read(file: &Path) -> Result<Value> {
    let raw: Value = if file == Path::new("-") {
        serde_json::from_reader(io::stdin().lock())
    } else {
        serde_json::from_slice(
            &fs::read(file).map_err(|e| invalid(format!("{}: {e}", file.display())))?,
        )
    }
    .map_err(invalid)?;
    if !raw.is_object() {
        return Err(invalid("Expected a JSON object"));
    }
    Ok(raw)
}

fn media_type(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase()
        .as_str()
    {
        "svg" => "image/svg+xml",
        "jpeg" | "jpg" => "image/jpeg",
        "png" => "image/png",
        "webp" => "image/webp",
        "gif" => "image/gif",
        "pdf" => "application/pdf",
        "txt" | "md" => "text/plain",
        "html" => "text/html",
        "json" => "application/json",
        "mp4" => "video/mp4",
        "mov" => "video/quicktime",
        "mp3" => "audio/mpeg",
        "m4a" => "audio/mp4",
        "wav" => "audio/wav",
        _ => "application/octet-stream",
    }
}

fn copy(path: &Path) -> io::Result<(fs::File, String, u64)> {
    let mut file = fs::File::open(path)?;
    let mut copy = tempfile::tempfile()?;
    let mut bytes = [0; 65536];
    let mut digest = Sha256::new();
    let mut size = 0;
    loop {
        let n = file.read(&mut bytes)?;
        if n == 0 {
            break;
        }
        digest.update(&bytes[..n]);
        copy.write_all(&bytes[..n])?;
        size += n as u64;
    }
    Ok((
        copy,
        format!("sha256:{}", hex::encode(digest.finalize())),
        size,
    ))
}

struct Files {
    specs: Vec<Value>,
    copies: Vec<fs::File>,
    html_warnings: Vec<QualityWarning>,
}

fn issues(items: Value) -> ServiceError {
    Failure(
        2,
        json!({"code":"validation_failed","pass":false,"issues":items}),
    )
    .into()
}

impl Files {
    fn prepare(
        data: &mut Value,
        file: Option<&Path>,
        extra: &Authoring,
        html_source: bool,
    ) -> Result<Self> {
        if data
            .get("mode")
            .is_some_and(|m| m != "staged" && m != "publish")
        {
            return Err(issues(json!([{"code":"invalid_mode","path":"/mode"}])));
        }
        let full = data.get("identity").is_some();
        if full && extra != &Authoring::default() {
            return Err(invalid("Use a creation manifest for authoring overrides"));
        }
        for (key, value) in [("lead", &extra.lead), ("context", &extra.context)] {
            if let Some(value) = value {
                data["presentation"]
                    .as_object_mut()
                    .ok_or_else(|| invalid("Supply presentation"))?
                    .insert(key.into(), json!(value));
            }
        }
        let count = extra.attach.len() + extra.brief.len();
        if extra.attach_label.len() > count || extra.attach_description.len() > count {
            return Err(invalid(
                "Supply at most one label and description per appended file",
            ));
        }
        let base = file.and_then(Path::parent).unwrap_or(Path::new(""));
        if full && data.get("comparisons").is_some() {
            return Err(issues(
                json!([{"code":"invalid_comparisons","path":"/comparisons","message":"comparisons is only accepted on creation manifests"}]),
            ));
        }
        if data.get("evidence").is_none() && !full {
            data["evidence"] = json!({"attachments":[]});
        }
        {
            let attachments = data["evidence"]
                .get_mut("attachments")
                .and_then(Value::as_array_mut)
                .ok_or_else(|| {
                    issues(json!([{"code":"invalid_evidence","path":"/evidence/attachments"}]))
                })?;
            for (i, path) in extra.attach.iter().chain(&extra.brief).enumerate() {
                let path = env::current_dir()?.join(path);
                let path = path
                    .to_str()
                    .ok_or_else(|| invalid("Attachment paths must be UTF-8"))?;
                let mut item = json!({"path":path});
                if i >= extra.attach.len() {
                    item["mediaType"] = json!("text/html");
                }
                if let Some(label) = extra.attach_label.get(i) {
                    item["label"] = json!(label);
                }
                if let Some(description) = extra.attach_description.get(i) {
                    item["accessibleDescription"] = json!(description);
                }
                attachments.push(item);
            }
        }
        let mut files = Self {
            specs: vec![],
            copies: vec![],
            html_warnings: vec![],
        };
        let compared = !full && data.get("comparisons").is_some();
        if compared {
            let mut comparison_files = Vec::new();
            let expanded =
                core::comparisons::expand_comparisons(&mut *data, ComparisonSource::Cli, |token| {
                    let path = base.join(token);
                    let (mut copy, digest, size) = copy(&path).map_err(|e| {
                        let looked = std::path::absolute(&path).unwrap_or_else(|_| path.clone());
                        ResolveError::MissingFile(format!("{}: {e}", looked.display()))
                    })?;
                    let image = core::comparisons::inspect_image(&mut copy, size)
                        .ok_or(ResolveError::NotImage)?;
                    let digest = digest.parse().map_err(|_| ResolveError::InvalidDigest)?;
                    copy.rewind()
                        .map_err(|e| ResolveError::MissingFile(e.to_string()))?;
                    comparison_files.push((
                        json!({"digest":digest,"byteSize":size,"mediaType":image.media_type}),
                        copy,
                    ));
                    Ok(ResolvedImage {
                        digest,
                        byte_size: size,
                        media_type: image.media_type,
                        width_px: image.width_px,
                        height_px: image.height_px,
                    })
                });
            if let Err(errors) = expanded {
                return Err(issues(json!(errors)));
            }
            for (spec, copy) in comparison_files {
                files.specs.push(spec);
                files.copies.push(copy);
            }
        }
        let attachments = data["evidence"]
            .get_mut("attachments")
            .and_then(Value::as_array_mut)
            .ok_or_else(|| {
                issues(json!([{"code":"invalid_evidence","path":"/evidence/attachments"}]))
            })?;
        let mut errors = vec![];
        let mut ids: HashSet<String> = attachments
            .iter()
            .filter_map(|item| item["id"].as_str().map(str::to_owned))
            .collect();
        for (index, item) in attachments.iter_mut().enumerate() {
            let Some(fields) = item.as_object_mut() else {
                continue;
            };
            let nested = fields
                .get_mut("availability")
                .and_then(Value::as_object_mut)
                .and_then(|a| a.remove("path"));
            let Some(local) = fields
                .remove("path")
                .or_else(|| fields.remove("localPath"))
                .or(nested)
            else {
                continue;
            };
            let path = base.join(
                local
                    .as_str()
                    .ok_or_else(|| invalid("Expected an attachment path"))?,
            );
            let mime = fields
                .entry("mediaType")
                .or_insert(json!(media_type(&path)));
            let html = mime.as_str().is_some_and(|value| {
                value
                    .split(';')
                    .next()
                    .unwrap_or_default()
                    .trim()
                    .eq_ignore_ascii_case("text/html")
            });
            if !full && html_source && fields.contains_key("webBrief") {
                errors.push(json!({"code":"html_source_conflict",
                    "path":format!("/evidence/attachments/{index}/webBrief"),
                    "message":"--html-source conflicts with explicit webBrief metadata"}));
                continue;
            }
            if !full && html {
                if html_source {
                    fields.insert("mediaType".into(), json!("text/plain"));
                } else {
                    fields.entry("webBrief").or_insert_with(|| {
                        json!({
                            "desktopPreferred": false, "allowedFocusIds": []
                        })
                    });
                }
            }
            let (copy, digest, size) = match copy(&path) {
                Ok(v) => v,
                Err(e) => {
                    errors.push(json!({"code":"unreadable_file",
                        "path":path.display().to_string(),"message":e.to_string()}));
                    continue;
                }
            };
            let availability = json!({"kind":"present","digest":digest,"byteSize":size});
            if let Some(provided) = fields
                .get_mut("availability")
                .and_then(Value::as_object_mut)
            {
                for key in ["kind", "digest", "byteSize"] {
                    provided
                        .entry(key)
                        .or_insert_with(|| availability[key].clone());
                }
            }
            if fields
                .get("availability")
                .is_some_and(|v| v != &availability)
            {
                errors.push(json!({"code":"digest_mismatch",
                    "path":path.display().to_string(),"actual":availability}));
                continue;
            }
            fields.insert("availability".into(), availability);
            if !fields.contains_key("id") {
                let mut n = 1;
                while ids.contains(&format!("file-{n}")) {
                    n += 1;
                }
                ids.insert(format!("file-{n}"));
                fields.insert("id".into(), json!(format!("file-{n}")));
            }
            fields.entry("accessibleDescription").or_insert(json!(path
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("Attachment")));
            fields.entry("blindSafe").or_insert(json!(false));
            let media_type_value = fields.get("mediaType").cloned().unwrap_or(Value::Null);
            let mut spec = json!({"digest":digest,"byteSize":size,"mediaType":media_type_value});
            for key in ["widthPx", "heightPx", "durationMs"] {
                if let Some(value) = fields.get(key) {
                    spec[key] = value.clone()
                }
            }
            files.specs.push(spec);
            files.copies.push(copy);
            if html && !html_source {
                let mut html_copy = files.copies.last().unwrap().try_clone()?;
                html_copy.rewind()?;
                let mut source = Vec::new();
                html_copy.read_to_end(&mut source)?;
                let report = inspect_html_brief(
                    &String::from_utf8_lossy(&source),
                    index,
                    fields
                        .get("label")
                        .and_then(Value::as_str)
                        .unwrap_or("HTML brief"),
                );
                if !report.issues.is_empty() {
                    return Err(issues(json!(report.issues)));
                }
                files.html_warnings.extend(report.warnings);
            }
        }
        if !errors.is_empty() {
            return Err(issues(json!(errors)));
        }
        if compared {
            let repeated = core::comparisons::repeated_images(data);
            if !repeated.is_empty() {
                return Err(issues(json!(repeated)));
            }
        }
        Ok(files)
    }

    fn upload(&self, client: &Client, data: &Value) -> Result<()> {
        if self.specs.is_empty() {
            return Ok(());
        }
        let response = client.post(
            "/v1/uploads/init",
            json!({"project":data["project"],
            "operationKind":data["interaction"]["kind"],"files":self.specs}),
        )?;
        if response["resolvedProjectId"] != data["project"] {
            return Err("upload project mismatch".into());
        }
        for upload in response["uploads"].as_array().ok_or("missing uploads")? {
            if upload["status"] == "alreadyPresent" {
                continue;
            }
            let i = self
                .specs
                .iter()
                .position(|s| s["digest"] == upload["digest"])
                .ok_or("unexpected upload digest")?;
            let mut copy = self.copies[i].try_clone()?;
            copy.rewind()?;
            client.upload(field(upload, "uploadId")?, copy)?;
        }
        Ok(())
    }
}

fn now() -> Result<Timestamp> {
    Ok(OffsetDateTime::now_utc().format(&Rfc3339)?.parse()?)
}

fn authority(kind: &Value) -> &'static str {
    match kind.as_str() {
        Some("artifact") => "informational",
        Some("permission") => "explicitGrant",
        _ => "advisoryDecision",
    }
}

fn apply_thread_url(
    data: &mut Value,
    explicit: Option<&core::ThreadUrl>,
    preferred: Option<&str>,
    t3: &T3HarnessAdapter,
) {
    let Some(presentation) = data.get_mut("presentation").and_then(Value::as_object_mut) else {
        return;
    };
    if let Some(link) = explicit {
        presentation.insert("threadUrl".into(), json!(link));
    } else if presentation.get("threadUrl").is_none_or(Value::is_null) {
        let link = preferred
            .map(String::from)
            .or_else(|| t3.verify_deep_link());
        if let Some(url) = link.and_then(|link| link.parse::<core::ThreadUrl>().ok()) {
            presentation.insert("threadUrl".into(), json!(url));
        }
    }
}

fn local_route() -> Value {
    json!({"routeRevision":1,"ownerConsumerId":"local","transport":"pollOnly"})
}

fn validate(data: &Value, at: Timestamp) -> Result<DecisionRequest> {
    let mut raw = data.clone();
    if raw.get("identity").is_none() {
        let kind = &data["interaction"]["kind"];
        let state = if data["mode"] == "staged" {
            "staged"
        } else if kind == "artifact" {
            "reference"
        } else {
            "open"
        };
        let mut revision = json!({"revision":1,"state":state,"updatedAt":at,"receivedAt":at,
            "contentDigest":format!("sha256:{}","0".repeat(64))});
        for key in ["expiresAt", "changeSummary", "invalidatedIds"] {
            if let Some(value) = data.get(key) {
                revision[key] = value.clone()
            }
        }
        let project = data["project"].as_str().unwrap_or("local");
        let fields = raw.as_object_mut().unwrap();
        for key in [
            "project",
            "explicitProject",
            "explicitProjectConfirmed",
            "mode",
            "idempotencyKey",
            "standaloneOwnerId",
            "t3Workflow",
            "conversationId",
            "changeSummary",
            "invalidatedIds",
            "markAnswers",
            "expiresAt",
        ] {
            fields.remove(key);
        }
        fields.entry("schemaVersion").or_insert(json!(1));
        raw["identity"] = json!({"requestId":"local","workspaceId":"local",
            "projectId":project,
            "conversationId":data["conversationId"].as_str().unwrap_or("local")});
        raw["revision"] = revision;
        raw["authority"] = json!({"kind":authority(kind),"recipientId":"local","publisherId":"local",
            "explicitProjectConfirmed":data["explicitProjectConfirmed"]==true});
        if raw.get("returnRoute").is_none() {
            raw["returnRoute"] = local_route();
        } else if let Some(route) = raw["returnRoute"].as_object_mut() {
            route.remove("webhookUrl");
        }
        if let Some(p) = raw["presentation"].as_object_mut() {
            p.entry("projectDisplay").or_insert(json!(project));
        }
        let request = core::decode_write::<DecisionRequest>(&raw).map_err(|e| issues(json!(e)))?;
        if let Some(digest) = core::canonical_content_digest(&request) {
            raw["revision"]["contentDigest"] = json!(digest);
        }
    }
    core::checked_request(&raw, at).map_err(|e| issues(json!(e)))
}

pub fn with_warnings(mut receipt: Value, html_warnings: &[QualityWarning]) -> Value {
    let request = DecisionRequest::deserialize(&receipt["request"]);
    receipt["warnings"] = json!(request
        .map(|r| AuthoringDiagnostics::collect(&r, html_warnings.to_vec()).warnings)
        .unwrap_or_default());
    receipt
}

fn submission(mut data: Value) -> Result<Value> {
    if data.get("identity").is_some() {
        for key in ["expiresAt", "changeSummary", "invalidatedIds"] {
            if let Some(v) = data["revision"].get(key).cloned() {
                data[key] = v;
            }
        }
        data["explicitProjectConfirmed"] =
            json!(data["authority"]["explicitProjectConfirmed"] == true);
        data["project"] = data["identity"]["projectId"].clone();
        for key in [
            "identity",
            "revision",
            "authority",
            "outcome",
            "clarifications",
            "returnRoute",
        ] {
            data.as_object_mut().unwrap().remove(key);
        }
    }
    if !data["presentation"].is_object() || !data["interaction"].is_object() {
        return Err(issues(
            json!([{"code":"invalid_payload","message":"Supply presentation and interaction."}]),
        ));
    }
    Ok(data)
}

pub fn revision(
    client: &Client,
    file: &Path,
    request: &Value,
    authoring: &Authoring,
    html_source: bool,
) -> Result<(Value, Option<Value>, Vec<QualityWarning>)> {
    let mut data = submission(read(file)?)?;
    let mark_answers = data.as_object_mut().and_then(|d| d.remove("markAnswers"));
    data["project"] = request["identity"]["projectId"].clone();
    let files = Files::prepare(&mut data, Some(file), authoring, html_source)?;
    let mut replacement = request.clone();
    for key in [
        "presentation",
        "evidence",
        "interaction",
        "requiredFeatures",
    ] {
        match data.get(key) {
            Some(value) => replacement[key] = value.clone(),
            None => drop(replacement.as_object_mut().unwrap().remove(key)),
        }
    }
    if let Some(version) = data.get("schemaVersion") {
        replacement["schemaVersion"] = version.clone();
    }
    replacement["authority"]["kind"] = json!(authority(&data["interaction"]["kind"]));
    if data["explicitProjectConfirmed"] == true {
        replacement["authority"]["explicitProjectConfirmed"] = json!(true);
    }
    if replacement["presentation"]["threadUrl"].is_null()
        && !request["presentation"]["threadUrl"].is_null()
    {
        replacement["presentation"]["threadUrl"] = request["presentation"]["threadUrl"].clone();
    }
    replacement["presentation"]["projectDisplay"] =
        request["presentation"]["projectDisplay"].clone();
    let revision = replacement["revision"]
        .as_object_mut()
        .ok_or("missing revision")?;
    let next = revision["revision"].as_u64().ok_or("missing revision")? + 1;
    revision.insert("revision".into(), json!(next));
    if revision["state"] != "staged" {
        let published = if data["interaction"]["kind"] == "artifact" {
            "reference"
        } else {
            "open"
        };
        revision.insert("state".into(), json!(published));
    }
    for key in ["expiresAt", "changeSummary", "invalidatedIds"] {
        match data.get(key) {
            Some(value) => revision.insert(key.into(), value.clone()),
            None => revision.remove(key),
        };
    }
    replacement.as_object_mut().unwrap().remove("outcome");
    let typed =
        core::decode_write::<DecisionRequest>(&replacement).map_err(|e| issues(json!(e)))?;
    if let Some(digest) = core::canonical_content_digest(&typed) {
        replacement["revision"]["contentDigest"] = json!(digest);
    }
    validate(&replacement, now()?)?;
    files.upload(client, &data)?;
    Ok((replacement, mark_answers, files.html_warnings))
}

impl Command {
    pub fn execute(self, client: &Client) -> Result<Value> {
        let (mut input, mut data, expected) = match self {
            Self::Example { kind } => return example(&kind),
            Self::Check {
                file,
                target,
                authoring,
                now: clock,
                thread_url,
                html_source,
            } => {
                let mut data = read(&file).map_err(|e| {
                    issues(json!([{"code":"invalid_manifest",
                    "path":file.display().to_string(),"message":e.to_string()}]))
                })?;
                let full = data.get("identity").is_some();
                if full && thread_url.is_some() {
                    return Err(invalid(
                        "--thread-url is only available for creation manifests",
                    ));
                }
                let files = Files::prepare(&mut data, Some(&file), &authoring, html_source)?;
                manifest_key(&data).map_err(|e| {
                    issues(json!([{"code":"invalid_idempotency_key",
                    "path":"/idempotencyKey","message":e.to_string()}]))
                })?;
                let (explicit, name) = target.names(&data);
                let workflow = routes::Routing::default()
                    .workflow(&data)
                    .map_err(|error| {
                        let message = error
                            .downcast_ref::<Failure>()
                            .and_then(|failure| failure.1["message"].as_str())
                            .map_or_else(|| error.to_string(), String::from);
                        issues(json!([{"code":"invalid_t3_workflow","path":"/t3Workflow",
                            "message":message}]))
                    })?;
                let owner = &data["standaloneOwnerId"];
                if !owner.is_null()
                    && owner
                        .as_str()
                        .and_then(|v| v.parse::<core::ConsumerId>().ok())
                        .is_none()
                {
                    return Err(issues(json!([{"code":"invalid_standalone_owner_id",
                        "path":"/standaloneOwnerId",
                        "message":"standaloneOwnerId must be a consumer ID"}])));
                }
                let is_workflow = workflow.is_some();
                let t3 = if is_workflow {
                    T3HarnessAdapter::default()
                } else {
                    client.t3.clone()
                };
                let use_t3 = t3.detect() && owner.is_null();
                if let Some(url) = t3.webhook_url.as_deref().filter(|_| use_t3) {
                    meatbox_harness::webhook_target(url).map_err(|e| {
                        issues(json!([{"code":"invalid_webhook_url",
                        "path":"/returnRoute/webhookUrl","message":e.to_string()}]))
                    })?;
                }
                let config = client.check_config(use_t3 && !full)?;
                let mut route_ready = !use_t3;
                let mut route_issue = Value::Null;
                let permission = data["interaction"]["kind"] == "permission" && !full;
                let online = if config.is_null() || full {
                    None
                } else {
                    let account = field(&config, "accountId")?.parse()?;
                    let ctx = if let Some(route) = workflow {
                        T3WorkflowHarnessAdapter::new(route).discover(account, None)?
                    } else if use_t3 {
                        let cid = data["conversationId"]
                            .as_str()
                            .map(str::parse)
                            .transpose()?;
                        t3.discover(account, cid)?
                    } else {
                        StandaloneHarnessAdapter::new(None, Some(Transport::PollOnly), None)
                            .discover(account, None)?
                    };
                    Some((ctx, serde_json::from_value::<Directory>(config)?))
                };
                let id = if full {
                    data["identity"]["projectId"].as_str().map(String::from)
                } else if let Some((ctx, directory)) = &online {
                    let resolved = project::select(directory, ctx, explicit, name, permission)
                        .map_err(|Failure(_, body)| issues(json!([body])))?;
                    if use_t3 {
                        let status = client.post(
                            "/v1/t3/return-route/status",
                            json!({
                                "conversationId":ctx.conversation_id,
                                "verifiedConversationLink":ctx.route.verified_conversation_link,
                                "projectId":resolved.project_id,"t3ProjectId":t3.t3_project_id,
                                "webhookUrl":t3.webhook_url
                            }),
                        )?;
                        route_ready = status["routeReady"] == true;
                        route_issue = status["routeIssue"].clone();
                    }
                    Some(resolved.project_id)
                } else {
                    if permission && explicit.is_none() && name.is_none() {
                        return Err(issues(
                            json!([{"code":"project_required","path":"/project"}]),
                        ));
                    }
                    explicit.or(name).map(String::from)
                };
                if !full {
                    let confirmed = target.confirmed(&data, |named| match &online {
                        Some((_, directory)) => project::resolve(directory, named).ok() == id,
                        None => Some(named) == id.as_deref(),
                    });
                    data["explicitProjectConfirmed"] = json!(confirmed);
                    data["project"] = json!(id);
                    let link = online
                        .as_ref()
                        .and_then(|(ctx, _)| ctx.thread_link.as_deref());
                    apply_thread_url(&mut data, thread_url.as_ref(), link, &client.t3);
                    if data.get("returnRoute").is_none() {
                        if is_workflow {
                            data["returnRoute"] = json!({"routeRevision":1,
                                "ownerConsumerId":"local","transport":"outboundConsumer"});
                        } else if use_t3 {
                            data["returnRoute"] = json!({"routeRevision":1,
                                "ownerConsumerId":"t3-pending","transport":"pollOnly"});
                        }
                    }
                    if use_t3 {
                        let verified = link.map(String::from).or_else(|| t3.verify_deep_link());
                        if let Some(url) = verified.filter(|url| core::ThreadUrl::is_t3(url)) {
                            let route = &mut data["returnRoute"];
                            if route.is_object() {
                                route["verifiedConversationLink"] = json!(url);
                            }
                        }
                    }
                }
                let request = validate(&data, clock.unwrap_or(now()?))?;
                let mut result = json!({"pass":true,"issues":[],"projectId":id,
                    "warnings":AuthoringDiagnostics::collect(&request, files.html_warnings.clone()).warnings,
                    "files":files.specs,"routeReady":route_ready});
                if route_issue.is_object() {
                    result["routeIssue"] = route_issue;
                } else if !route_ready {
                    result["routeHint"] = json!(routes::WEBHOOK_HINT);
                }
                return Ok(result);
            }
            Self::Ask {
                input,
                question,
                choice,
                recommend,
                scope,
                consequences,
                note_required,
                what_waits,
            } => {
                let interaction = if choice.is_empty() {
                    json!({"kind":"response"})
                } else {
                    let mut choices = vec![];
                    for option in choice {
                        let mut parts = option.splitn(3, ':');
                        let id = parts.next().unwrap();
                        let label = parts.next().unwrap_or_default();
                        let effect = parts.next().unwrap_or(label);
                        if label.trim().is_empty() || effect.trim().is_empty() {
                            return Err(invalid("Use --choice ID:LABEL[:EFFECT]"));
                        }
                        choices.push(
                            json!({"id":id,"label":label,"effect":effect,"attachmentIds":[]}),
                        );
                    }
                    let mut spec = json!({"kind":"choice","choices":choices,
                        "allowCustomResponse":false,"optionalScopes":scope});
                    if note_required {
                        spec["noteRequired"] = json!(true);
                    }
                    if let Some(id) = recommend {
                        spec["recommendedChoiceId"] = json!(id);
                    }
                    spec
                };
                let mut data =
                    json!({"presentation":{"question":question},"interaction":interaction});
                consequences.apply(&mut data);
                if let Some(v) = what_waits {
                    data["presentation"]["whatWaits"] = json!(v);
                }
                (input, data, "ask")
            }
            Self::Ready { input } => {
                let title = input.title.as_ref().or(input.summary.as_ref());
                if title.is_none() && input.file.is_none() {
                    return Err(invalid("Supply --title, --summary or --file"));
                }
                let data = json!({"presentation":{"question":title},
                    "interaction":{"kind":"artifact",
                    "whatChanged":input.summary.as_ref().or(title)}});
                (input, data, "artifact")
            }
            Self::RequestPermission {
                input,
                grant,
                consequences,
            } => {
                if input.expires_in.is_some() {
                    return Err(invalid(
                        "Use --expires-at with the expiry in the executor batch manifest",
                    ));
                }
                let data = if input.file.is_some() {
                    Value::Null
                } else {
                    let mut data = grant.manifest()?;
                    consequences.apply(&mut data);
                    if input.expires_at.is_none() {
                        return Err(invalid("Supply --expires-at"));
                    }
                    data
                };
                (input, data, "permission")
            }
        };
        if let Some(file) = &input.file {
            data = submission(read(file)?)?;
        }
        if !input.compare.is_empty() {
            let cwd = env::current_dir()?;
            let entries = data
                .as_object_mut()
                .ok_or_else(|| invalid("manifest must be an object"))?
                .entry("comparisons")
                .or_insert_with(|| json!([]))
                .as_array_mut()
                .ok_or_else(|| invalid("comparisons must be an array"))?;
            for value in &input.compare {
                let mut parts = value.splitn(4, '|').map(str::trim);
                let mut next = || parts.next().unwrap_or_default();
                let image = |part: &str| {
                    if part.is_empty() {
                        String::new()
                    } else {
                        cwd.join(part).to_string_lossy().into_owned()
                    }
                };
                entries.push(json!({"name":next(),"before":image(next()),
                    "after":image(next()),"changes":next()}));
            }
        }
        if let Some(expiry) = &input.expires_at {
            let at = OffsetDateTime::parse(expiry, &Rfc3339).map_err(invalid)?;
            data["expiresAt"] = json!(at.to_offset(time::UtcOffset::UTC).format(&Rfc3339)?);
        }
        let kind = field(&data["interaction"], "kind").map_err(invalid)?;
        if (expected == "ask" && matches!(kind, "permission" | "artifact"))
            || (expected != "ask" && expected != kind)
        {
            return Err(invalid(
                "Use ready for artifact, request-permission for permission and ask for decisions",
            ));
        }
        let permission = kind == "permission";
        let artifact = kind == "artifact";
        if let Some(title) = input.title {
            data["presentation"]["title"] = json!(title);
        }
        if let Some(summary) = input.summary {
            data["presentation"]["summary"] = json!(summary);
        }
        for (kind, values) in [("issue", input.issue), ("pullRequest", input.pr)] {
            for value in values {
                let (label, rest) = value
                    .split_once('|')
                    .ok_or_else(|| invalid("Use LABEL|[TITLE|]URL"))?;
                let (title, url) = rest
                    .rsplit_once('|')
                    .map_or((None, rest), |(title, url)| (Some(title.trim()), url));
                let url = url.trim().parse::<core::SourceUrl>().map_err(invalid)?;
                let mut source = json!({"kind":kind,"label":label.trim(),"url":url});
                if let Some(title) = title {
                    source["title"] = json!(title);
                }
                data["presentation"]
                    .as_object_mut()
                    .ok_or_else(|| invalid("Supply presentation"))?
                    .entry("sources")
                    .or_insert_with(|| json!([]))
                    .as_array_mut()
                    .ok_or_else(|| invalid("Supply sources as an array"))?
                    .push(source);
            }
        }
        if let Some(url) = input.thread_url {
            data["presentation"]["threadUrl"] = json!(url);
        }
        let files = Files::prepare(
            &mut data,
            input.file.as_deref(),
            &input.authoring,
            input.html_source,
        )?;
        let workflow = input.routing.workflow(&data)?;
        data.as_object_mut().unwrap().remove("t3Workflow");
        if input.routing.conversation.is_none() {
            if let Some(cid) = data["conversationId"].as_str() {
                input.routing.conversation = Some(cid.parse().map_err(invalid)?);
            }
        }
        if input.routing.owner.is_none() {
            if let Some(owner) = data["standaloneOwnerId"].as_str() {
                input.routing.owner = Some(owner.parse().map_err(invalid)?);
            }
        }
        let key = match input.idempotency_key {
            Some(key) => key,
            None => match manifest_key(&data)? {
                Some(key) => key,
                None => client::idempotency_key()?,
            },
        };
        let mut intent = json!({"content":data,"staged":input.staged,
            "routing":input.routing.intent(workflow.as_ref()),"expiresIn":input.expires_in,
            "expiresAt":input.expires_at,"project":input.target.project,
            "explicitProject":input.target.explicit_project});
        let wait = input.routing.wait;
        let explicit_transport = input.routing.explicit_transport();
        let webhook_flag = input.routing.webhook_flag().is_some();
        let ctx = input.routing.discover(client, workflow)?;
        apply_thread_url(&mut data, None, ctx.thread_link.as_deref(), &client.t3);
        intent["ownerConsumerId"] = json!(ctx.owner_consumer_id);
        intent["conversationId"] = json!(ctx.conversation_id);
        intent["workspace"] = json!({
            "path":hex::encode(Sha256::digest(ctx.workspace_path.as_os_str().as_encoded_bytes())),
            "repoRemote":ctx.repo_remote,"branch":ctx.branch,"projectHints":ctx.project_hints});
        let t3_webhook = (ctx.harness_kind == "t3" && !webhook_flag)
            .then(|| client.t3.webhook_url.clone())
            .flatten();
        let explicit_transport = explicit_transport || t3_webhook.is_some();
        intent["t3WebhookUrl"] = json!(t3_webhook);
        let record = ctx.clone().into_record();
        if record.harness_kind != "t3" || record.route.transport != Transport::PollOnly {
            record.validate()?;
        }
        let staged = input.staged || data["mode"] == "staged";
        if wait && (staged || artifact) {
            return Err(invalid("--wait requires a published decision"));
        }
        let store = client.store()?;
        let path = attempt_path(client, &record.account_scope, &key)?;
        let (body, owned, retry) = match Attempt::load(&path)? {
            Some(saved) if saved.intent == intent => (saved.body, true, true),
            saved => {
                let (explicit, name) = input.target.names(&data);
                let directory = client.directory()?;
                let project = project::select(&directory, &ctx, explicit, name, permission)?;
                let confirmed = input.target.confirmed(&data, |named| {
                    project::resolve(&directory, named).is_ok_and(|id| id == project.project_id)
                });
                if permission && !confirmed {
                    return Err(invalid("Confirm --project with --explicit-project"));
                }
                data["project"] = json!(project.project_id);
                data.as_object_mut().unwrap().remove("explicitProject");
                data["explicitProjectConfirmed"] = json!(confirmed);
                data["mode"] = json!(if staged { "staged" } else { "publish" });
                data["conversationId"] = json!(record.conversation_id);
                data["returnRoute"] = routes::wire(&record);
                data["idempotencyKey"] = json!(key);
                if let Some(seconds) = input.expires_in {
                    let end = OffsetDateTime::now_utc()
                        .checked_add(time::Duration::seconds(
                            seconds.try_into().map_err(invalid)?,
                        ))
                        .ok_or_else(|| invalid("invalid expiry"))?;
                    data["expiresAt"] = json!(end.format(&Rfc3339).map_err(invalid)?);
                }
                validate(&data, now()?)?;
                if let Some(workflow) = &record.t3_workflow {
                    data["t3Workflow"] = json!(workflow);
                    data["waitSchema"] = json!(["requestId", "eventId"]);
                }
                store.reserve_t3_webhook(&record)?;
                if record.harness_kind == "t3" {
                    data["t3ProjectId"] = json!(client.t3.t3_project_id);
                    if !explicit_transport {
                        data["returnRoute"] = json!({
                            "ownerConsumerId":record.route.owner_consumer_id,
                            "verifiedConversationLink":record.route.verified_conversation_link
                        });
                    }
                }
                let attempt = Attempt {
                    intent: intent.clone(),
                    body: data,
                };
                match saved {
                    Some(_) => (attempt.body, false, false),
                    None if attempt.save(&path, false)? => (attempt.body, true, false),
                    None => match Attempt::load(&path)? {
                        Some(raced) if raced.intent == intent => (raced.body, true, true),
                        _ => (attempt.body, false, false),
                    },
                }
            }
        };
        let switch = explicit_transport
            && owned
            && store
                .route(&record.conversation_id)?
                .is_some_and(|current| {
                    (current.route.transport != record.route.transport
                        || current.webhook_url != record.webhook_url)
                        && (record.harness_kind == "t3"
                            || current.route.transport != Transport::PollOnly)
                });
        if switch && !retry {
            routes::register(client, record.clone(), false)?;
        }
        files.upload(client, &body)?;
        let created = match client.post("/v1/requests", body.clone()) {
            Err(error) if switch && retry && route_conflict(&error) => {
                routes::register(client, record.clone(), false)?;
                client.post("/v1/requests", body.clone())
            }
            created => created,
        };
        let mut result = match created {
            Ok(result) => result,
            Err(error) => {
                if owned && rejected(&error) {
                    fs::remove_file(&path)?;
                }
                return Err(with_key(error, &key, None));
            }
        };
        let id: Option<RequestId> = result["requestId"].as_str().and_then(|v| v.parse().ok());
        let finish = || -> Result<Value> {
            let id = id.as_ref().ok_or("missing requestId")?;
            let mut local = routes::wire(&record);
            local["routeRevision"] = body["returnRoute"]["routeRevision"].clone();
            let bound = body["returnRoute"] == local;
            if !owned {
                Attempt { intent, body }.save(&path, true)?;
            }
            result["idempotencyKey"] = json!(key);
            let (card, open) = core::request_links(&record.account_scope, id);
            result["cardUrl"] = json!(card);
            result["openUrl"] = json!(open);
            if result["routeReady"] == false {
                let revision: u32 = serde_json::from_value(result["revision"].clone())?;
                let link = record
                    .route
                    .verified_conversation_link
                    .as_deref()
                    .ok_or("missing T3 link")?;
                let task = match result["setup"]["schedule_task"].take() {
                    Value::Null => {
                        meatbox_harness::legacy_webhook_task(record.account_scope.as_str(), link)
                    }
                    task => task,
                };
                result["setup"] = json!({
                    "schedule_task":task,
                    "argv":["meatbox","connect","t3","--publish",id,"--revision",
                        revision.to_string(),"--scheduled-task-id","<task>","--webhook-url","<url>"]
                });
                if result["state"] == "staged" {
                    let session = client.get("/v1/session")?;
                    let routes = session["allowedOperations"]
                        .as_array()
                        .is_some_and(|ops| ops.iter().any(|op| op == "*" || op == "route"));
                    let next = if routes {
                        format!(
                            "Staged (not yet published). Use setup.schedule_task in this thread, \
                             then run meatbox connect t3 --scheduled-task-id <task> \
                             --webhook-url <url> --publish {} --revision {}. With Connect off, \
                             replace the task and webhook flags with --challenge.",
                            id.as_str(),
                            revision
                        )
                    } else {
                        result["setup"]["ownerArgv"] = result["setup"]["argv"].take();
                        result["setup"]["argv"] =
                            json!(["meatbox", "publish", id, "--revision", revision.to_string()]);
                        format!(
                            "Staged. This credential lacks route permission. Have an account owner \
                             use setup.schedule_task in this thread and run meatbox connect t3 \
                             --publish {id} --revision {revision} --scheduled-task-id <task> \
                             --webhook-url <url>. With Connect off, replace the task and webhook \
                             flags with --challenge, create the disabled task, then replace \
                             --challenge with --scheduled-task-id <task> --nonce <nonce>. \
                             The original publisher then runs meatbox publish {id} --revision \
                             {revision}.",
                            id=id.as_str()
                        )
                    };
                    let fix = result["routeIssue"]["fix"].as_str().map(str::to_owned);
                    let next = fix.unwrap_or(next);
                    eprintln!("{next}");
                    result["nextAction"] = json!(next);
                }
            }
            if bound
                && (record.harness_kind != "t3" || record.route.transport != Transport::PollOnly)
                && (result["replayed"] != true || store.route(&record.conversation_id)?.is_none())
            {
                let version = result["request"]["returnRoute"]["routeRevision"].clone();
                routes::remember(&store, record, serde_json::from_value(version)?)?;
            }
            if wait {
                result["event"] = events::wait_for(client, id, None, false)?;
            }
            Ok(result)
        };
        finish()
            .map(|receipt| with_warnings(receipt, &files.html_warnings))
            .map_err(|error| with_key(error, &key, id.as_ref()))
    }
}

fn route_conflict(error: &ServiceError) -> bool {
    error
        .downcast_ref::<Failure>()
        .is_some_and(|Failure(_, body)| body["code"] == "route_conflict")
}

fn rejected(error: &ServiceError) -> bool {
    error
        .downcast_ref::<Failure>()
        .is_some_and(|Failure(_, body)| {
            body["status"]
                .as_u64()
                .is_some_and(|status| (400..500).contains(&status))
                && body["code"] != "idempotency_key_conflict"
        })
}

fn with_key(
    error: ServiceError,
    key: &core::IdempotencyKey,
    request: Option<&RequestId>,
) -> ServiceError {
    let unknown = !rejected(&error);
    let (exit, mut body) = match error.downcast::<Failure>() {
        Ok(failure) => (failure.0, failure.1),
        Err(error) => (
            1,
            json!({"code":"operation_failed","message":error.to_string()}),
        ),
    };
    body["idempotencyKey"] = json!(key);
    if let Some(id) = request {
        body["requestId"] = json!(id);
        body["hint"] = json!(format!(
            "Request {} exists. Retry with --idempotency-key {} and the same arguments to finish.",
            id.as_str(),
            key.as_str()
        ));
    } else if unknown {
        body["hint"] = json!(format!(
            "The request may exist. Retry with --idempotency-key {} to reconcile.",
            key.as_str()
        ));
    }
    Failure(exit, body).into()
}

#[derive(Serialize, Deserialize)]
struct Attempt {
    intent: Value,
    body: Value,
}

impl Attempt {
    fn load(path: &Path) -> Result<Option<Self>> {
        match fs::read(path) {
            Ok(bytes) => Ok(Some(serde_json::from_slice(&bytes)?)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    fn save(&self, path: &Path, overwrite: bool) -> Result<bool> {
        let mut tmp = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
        tmp.write_all(&serde_json::to_vec(self)?)?;
        if overwrite {
            tmp.persist(path)?;
            return Ok(true);
        }
        match tmp.persist_noclobber(path) {
            Ok(_) => Ok(true),
            Err(error) if error.error.kind() == io::ErrorKind::AlreadyExists => Ok(false),
            Err(error) => Err(error.into()),
        }
    }
}

fn attempt_path(
    client: &Client,
    account: &AccountId,
    key: &core::IdempotencyKey,
) -> Result<PathBuf> {
    let dir = client
        .state
        .join("accounts")
        .join(hex::encode(Sha256::digest(account.as_str())))
        .join("attempts")
        .join(hex::encode(Sha256::digest(client.credential_id()?)));
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)?;
    Ok(dir.join(format!(
        "{}.json",
        hex::encode(Sha256::digest(key.as_str()))
    )))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{ffi::OsString, os::unix::ffi::OsStringExt};

    #[test]
    fn non_utf8_attachment_path_is_an_argument_error() {
        let mut data = json!({"presentation":{"question":"Which?"},
            "interaction":{"kind":"response"}});
        let path = PathBuf::from(OsString::from_vec(vec![b'p', 0xff]));
        let error = Files::prepare(
            &mut data,
            None,
            &Authoring {
                attach: vec![path],
                ..Default::default()
            },
            false,
        )
        .err()
        .unwrap();
        assert_eq!(error.downcast_ref::<Failure>().unwrap().0, 2);
    }

    #[test]
    fn unknown_submission_status_reports_the_key() {
        let key: core::IdempotencyKey = "key_unknown".parse().unwrap();
        let error = with_key("connection reset".into(), &key, None);
        let Failure(exit, body) = error.downcast_ref::<Failure>().unwrap();
        assert_eq!(*exit, 1);
        assert_eq!(body["idempotencyKey"], "key_unknown");
        assert!(body["hint"].as_str().unwrap().contains("key_unknown"));
        let server = Failure(1, json!({"code":"internal","status":500})).into();
        let Failure(_, body) = with_key(server, &key, None)
            .downcast::<Failure>()
            .map(|f| *f)
            .unwrap();
        assert_eq!(body["idempotencyKey"], "key_unknown");
        assert!(body["hint"].is_string());
    }
}
