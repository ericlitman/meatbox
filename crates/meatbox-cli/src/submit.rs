use super::*;
use meatbox_core::{self as core, DecisionRequest, Timestamp, Transport};
use meatbox_harness::{HarnessAdapter, StandaloneHarnessAdapter, T3HarnessAdapter};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, Read},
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
        #[arg(long, help = "Validate at this UTC timestamp")]
        now: Option<Timestamp>,
    },
    #[command(
        about = "Request a decision or open response",
        after_help = concat!(
            "meatbox ask -p demo --question 'Which build?' --choice a:Alpha --choice b:Beta\n",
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
        #[arg(long, conflicts_with = "file")]
        #[arg(help = "Name the action blocked on this answer")]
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
            "Use USD:2.00 for a cap and sha256:<hex> for each input digest. Fees are ",
            "included and retries are disabled.",
        )
    )]
    RequestPermission {
        #[command(flatten)]
        input: Input,
        #[command(flatten)]
        grant: Permission,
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

    fn confirmed(&self, data: &Value) -> bool {
        self.explicit_project.is_some()
            || data["explicitProject"].is_string()
            || data["explicitProjectConfirmed"] == true
    }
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
    #[arg(long, help = "Upload a local file (repeatable)")]
    attach: Vec<PathBuf>,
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
    #[arg(long, conflicts_with = "file", value_name = "ID")]
    #[arg(help = "Name the executor (defaults to the route owner)")]
    executor: Option<String>,
    #[arg(long, conflicts_with = "file", value_name = "ID")]
    #[arg(help = "Identify the batch of actions")]
    batch_id: Option<String>,
    #[arg(long, conflicts_with = "file", value_name = "N")]
    #[arg(help = "Set the batch revision (defaults to 1)")]
    batch_revision: Option<u32>,
    #[arg(long, conflicts_with = "file", value_name = "DIGEST")]
    #[arg(help = "Supply the batch SHA-256 digest")]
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

fn money(value: &str) -> Value {
    let (currency, amount) = value.split_once([':', ' ']).unwrap_or(("USD", value));
    json!({"currency":currency,"amount":amount})
}

impl Permission {
    fn manifest(self) -> Value {
        let mut spec = json!({"kind":"permission","action":self.action,"payer":self.payer,
            "vendor":self.vendor,
            "quantity":self.quantity,"unit":self.unit,"immutableInputs":self.input_digest,
            "totalCap":money(self.total_cap.as_deref().unwrap_or_default()),"feesIncluded":true,
            "maxRetries":0,"refusalOutcome":self.refusal_outcome,
            "batchRevision":self.batch_revision.unwrap_or(1)});
        if let Some(cap) = self.per_item_cap {
            spec["perItemCap"] = money(&cap);
        }
        let digest = hex::encode(Sha256::digest(core::canonical_json(&spec)));
        spec["batchDigest"] = json!(self
            .batch_digest
            .map_or_else(|| format!("sha256:{digest}"), |v| v.as_str().to_owned()));
        spec["batchId"] = json!(self.batch_id.unwrap_or(digest));
        if let Some(executor) = self.executor {
            spec["executorId"] = json!(executor);
        }
        let question = format!("Allow {}?", self.action.as_deref().unwrap_or_default());
        json!({"presentation":{"question":question},"interaction":spec})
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
    macro_rules! examples {
        ($($name:literal),*)=>{match kind {
            $($name=>include_str!(concat!(
                "../../../skills/meatbox/references/examples/",$name,".json"
            )),)*
            _=>return Err(invalid(concat!("Choose one of: ",$($name," ",)*))),
        }}
    }
    Ok(serde_json::from_str(examples!(
        "single_choice",
        "multi_select",
        "approval",
        "permission",
        "visual_comparison",
        "blinded_study",
        "media_review",
        "open_response",
        "artifact",
        "ask_back",
        "staged_then_publish"
    ))?)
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

fn hash(path: &Path) -> io::Result<(String, u64)> {
    let mut file = fs::File::open(path)?;
    let mut bytes = [0; 65536];
    let mut digest = Sha256::new();
    let mut size = 0;
    loop {
        let n = file.read(&mut bytes)?;
        if n == 0 {
            break;
        }
        digest.update(&bytes[..n]);
        size += n as u64;
    }
    Ok((format!("sha256:{}", hex::encode(digest.finalize())), size))
}

struct Files {
    specs: Vec<Value>,
    paths: Vec<PathBuf>,
}

fn issues(items: Value) -> ServiceError {
    Failure(
        2,
        json!({"code":"validation_failed","pass":false,"issues":items}),
    )
    .into()
}

impl Files {
    fn prepare(data: &mut Value, file: Option<&Path>, extra: &[PathBuf]) -> Result<Self> {
        if data
            .get("mode")
            .is_some_and(|m| m != "staged" && m != "publish")
        {
            return Err(issues(json!([{"code":"invalid_mode","path":"/mode"}])));
        }
        let base = file.and_then(Path::parent).unwrap_or(Path::new(""));
        if data.get("evidence").is_none() && data.get("identity").is_none() {
            data["evidence"] = json!({"attachments":[]});
        }
        let attachments = data["evidence"]
            .get_mut("attachments")
            .and_then(Value::as_array_mut)
            .ok_or_else(|| {
                issues(json!([{"code":"invalid_evidence","path":"/evidence/attachments"}]))
            })?;
        for path in extra {
            attachments.push(json!({"path":env::current_dir()?.join(path)}));
        }
        let mut files = Self {
            specs: vec![],
            paths: vec![],
        };
        let mut errors = vec![];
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
            let (digest, size) = match hash(&path) {
                Ok(v) => v,
                Err(e) => {
                    errors.push(
                        json!({"code":"unreadable_file","path":path,"message":e.to_string()}),
                    );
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
                errors.push(json!({"code":"digest_mismatch","path":path,"actual":availability}));
                continue;
            }
            fields.insert("availability".into(), availability);
            fields
                .entry("id")
                .or_insert(json!(format!("file-{}", index + 1)));
            fields.entry("accessibleDescription").or_insert(json!(path
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("Attachment")));
            fields.entry("blindSafe").or_insert(json!(false));
            fields
                .entry("mediaType")
                .or_insert(json!(media_type(&path)));
            let mut spec = json!({"digest":digest,"byteSize":size,"mediaType":item["mediaType"]});
            for key in ["widthPx", "heightPx", "durationMs"] {
                if let Some(value) = item.get(key) {
                    spec[key] = value.clone()
                }
            }
            files.specs.push(spec);
            files.paths.push(path);
        }
        if !errors.is_empty() {
            return Err(issues(json!(errors)));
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
            client.upload(field(upload, "uploadId")?, fs::File::open(&self.paths[i])?)?;
        }
        Ok(())
    }
}

fn now() -> Result<Timestamp> {
    Ok(OffsetDateTime::now_utc().format(&Rfc3339)?.parse()?)
}

fn validate(data: &Value, at: Timestamp) -> Result<()> {
    let mut raw = data.clone();
    if raw.get("identity").is_none() {
        let kind = &data["interaction"]["kind"];
        let authority = match kind.as_str() {
            Some("artifact") => "informational",
            Some("permission") => "explicitGrant",
            _ => "advisoryDecision",
        };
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
            "conversationId",
            "changeSummary",
            "invalidatedIds",
            "expiresAt",
        ] {
            fields.remove(key);
        }
        fields.entry("schemaVersion").or_insert(json!(1));
        raw["identity"] = json!({"requestId":"local","workspaceId":"local",
            "projectId":project,
            "conversationId":data["conversationId"].as_str().unwrap_or("local")});
        raw["revision"] = revision;
        raw["authority"] = json!({"kind":authority,"recipientId":"local","publisherId":"local",
            "explicitProjectConfirmed":data["explicitProjectConfirmed"]==true});
        if raw.get("returnRoute").is_none() {
            raw["returnRoute"] = json!({"routeRevision":1,
                "ownerConsumerId":"local","transport":"pollOnly"});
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
    let errors = core::validate_publish(&raw, at);
    if errors.is_empty() {
        Ok(())
    } else {
        Err(issues(json!(errors)))
    }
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
        for key in [
            "identity",
            "revision",
            "schemaVersion",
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

pub fn revision(client: &Client, file: &Path, request: &Value) -> Result<Value> {
    let mut data = submission(read(file)?)?;
    data["project"] = request["identity"]["projectId"].clone();
    let files = Files::prepare(&mut data, Some(file), &[])?;
    let mut replacement = request.clone();
    for key in ["presentation", "evidence", "interaction"] {
        replacement[key] = data[key].clone();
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
    Ok(replacement)
}

impl Command {
    pub fn execute(self, client: &Client) -> Result<Value> {
        let (mut input, mut data, expected) = match self {
            Self::Example { kind } => return example(&kind),
            Self::Check {
                file,
                target,
                now: clock,
            } => {
                let mut data = read(&file).map_err(|e| {
                    issues(json!([{"code":"invalid_manifest",
                    "path":file,"message":e.to_string()}]))
                })?;
                let files = Files::prepare(&mut data, Some(&file), &[])?;
                let config = client.cached()?;
                let (explicit, name) = target.names(&data);
                let full = data.get("identity").is_some();
                let t3 = T3HarnessAdapter::from_env();
                let use_t3 = t3.detect() && data["standaloneOwnerId"].is_null();
                let mut route_ready = !use_t3 || t3.webhook_url.is_some();
                let permission = data["interaction"]["kind"] == "permission" && !full;
                let id = if config.is_null() {
                    if permission && explicit.is_none() && name.is_none() {
                        return Err(issues(
                            json!([{"code":"project_required","path":"/project"}]),
                        ));
                    }
                    explicit
                        .or(name)
                        .or(data["identity"]["projectId"].as_str())
                        .map(String::from)
                } else {
                    let account = field(&config, "accountId")?.parse()?;
                    let ctx = if use_t3 {
                        let cid = data["conversationId"]
                            .as_str()
                            .map(str::parse)
                            .transpose()?;
                        let ctx = t3.discover(account, cid)?;
                        route_ready =
                            route_ready || routes::registered_webhook(client, &ctx)?.is_some();
                        ctx
                    } else {
                        StandaloneHarnessAdapter::new(None, Some(Transport::PollOnly), None)
                            .discover(account, None)?
                    };
                    let directory = serde_json::from_value(config)?;
                    let resolved = project::select(&directory, &ctx, explicit, name, permission)
                        .map_err(|Failure(_, body)| issues(json!([body])))?;
                    Some(resolved.project_id)
                };
                if !full {
                    data["explicitProjectConfirmed"] = json!(target.confirmed(&data));
                    data["project"] = json!(id);
                }
                validate(&data, clock.unwrap_or(now()?))?;
                let mut result = json!({"pass":true,"issues":[],"projectId":id,
                    "files":files.specs,"routeReady":route_ready});
                if !route_ready {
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
                    if let Some(id) = recommend {
                        spec["recommendedChoiceId"] = json!(id);
                    }
                    spec
                };
                let mut data =
                    json!({"presentation":{"question":question},"interaction":interaction});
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
            Self::RequestPermission { input, grant } => (input, grant.manifest(), "permission"),
        };
        if let Some(file) = &input.file {
            data = submission(read(file)?)?;
        }
        if let Some(expiry) = input.expires_at {
            let at = OffsetDateTime::parse(&expiry, &Rfc3339).map_err(invalid)?;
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
        let files = Files::prepare(&mut data, input.file.as_deref(), &input.attach)?;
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
        let wait = input.routing.wait;
        let ctx = input.routing.discover(client)?;
        let (explicit, name) = input.target.names(&data);
        let project = project::select(&client.directory()?, &ctx, explicit, name, permission)?;
        let confirmed = input.target.confirmed(&data);
        if permission && !confirmed {
            return Err(invalid("Confirm --project with --explicit-project"));
        }
        data["project"] = json!(project.project_id);
        data.as_object_mut().unwrap().remove("explicitProject");
        data["explicitProjectConfirmed"] = json!(confirmed);
        let record = ctx.into_record();
        if record.harness_kind != "t3" || record.webhook_url.is_some() {
            record.validate()?;
        }
        let setup = record.harness_kind == "t3" && record.webhook_url.is_none() && !artifact;
        let requested_stage = input.staged || data["mode"] == "staged";
        let staged = setup || requested_stage;
        if wait && (staged || artifact) {
            return Err(invalid("--wait requires a published decision"));
        }
        data["mode"] = json!(if staged { "staged" } else { "publish" });
        data["conversationId"] = json!(record.conversation_id);
        data["returnRoute"] = routes::wire(&record);
        if permission && input.file.is_none() && data["interaction"].get("executorId").is_none() {
            data["interaction"]["executorId"] = json!(record.route.owner_consumer_id);
        }
        let store = client.store()?;
        let key = match input.idempotency_key {
            Some(key) => json!(key),
            None if data.get("idempotencyKey").is_some() => json!(field(&data, "idempotencyKey")
                .map_err(invalid)?
                .parse::<core::IdempotencyKey>()
                .map_err(invalid)?),
            None => json!(client::idempotency_key()?),
        };
        data["idempotencyKey"] = key.clone();
        if let Some(seconds) = input.expires_in {
            let start = attempt_time(client, &record.account_scope, &key)?;
            let end = start
                .checked_add(time::Duration::seconds(
                    seconds.try_into().map_err(invalid)?,
                ))
                .ok_or_else(|| invalid("invalid expiry"))?;
            data["expiresAt"] = json!(end.format(&Rfc3339).map_err(invalid)?);
        }
        validate(&data, now()?)?;
        files.upload(client, &data)?;
        let mut result = client.post("/v1/requests", data)?;
        result["idempotencyKey"] = key;
        let id: RequestId = field(&result, "requestId")?.parse()?;
        if setup {
            if !requested_stage && result["state"] == "staged" {
                let next = format!(
                    "Staged (not yet published): create a T3 webhook once per conversation via \
                     schedule_task ({{type:\"webhook\", bindToCurrentThread:true}}), then run: \
                     meatbox connect t3 --webhook-url <url> --publish {} --revision {}",
                    id.as_str(),
                    result["revision"]
                );
                eprintln!("{next}");
                result["nextAction"] = json!(next);
            }
            result["setup"] = T3HarnessAdapter::default()
                .setup(&id, serde_json::from_value(result["revision"].clone())?)
                .ok_or("missing setup")?;
        } else if record.harness_kind != "t3" || record.webhook_url.is_some() {
            routes::remember(
                &store,
                record,
                serde_json::from_value(result["request"]["returnRoute"]["routeRevision"].clone())?,
            )?;
        }
        if wait {
            result["event"] = events::wait_for(client, &id, None, false)?;
        }
        Ok(result)
    }
}

fn attempt_time(client: &Client, account: &AccountId, key: &Value) -> Result<OffsetDateTime> {
    let dir = client
        .state
        .join("accounts")
        .join(hex::encode(Sha256::digest(account.as_str())))
        .join("attempts");
    fs::create_dir_all(&dir)?;
    let path = dir.join(format!(
        "{}.start",
        hex::encode(Sha256::digest(key.to_string()))
    ));
    if !path.exists() {
        use std::io::Write;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        tmp.write_all(OffsetDateTime::now_utc().format(&Rfc3339)?.as_bytes())?;
        if let Err(e) = tmp.persist_noclobber(&path) {
            if e.error.kind() != io::ErrorKind::AlreadyExists {
                return Err(e.into());
            }
        }
    }
    Ok(OffsetDateTime::parse(&fs::read_to_string(path)?, &Rfc3339)?)
}
