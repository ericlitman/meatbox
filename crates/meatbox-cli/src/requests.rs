use super::*;
use meatbox_core::MarkAnswer;

#[derive(Subcommand)]
pub enum Command {
    #[command(about = "Download and verify reply attachments")]
    Download {
        request_id: RequestId,
        digest: Option<meatbox_core::ContentDigest>,
        #[arg(long, help = "Destination directory, or a file for one digest")]
        out: Option<PathBuf>,
        #[arg(long, help = "Replace existing files")]
        force: bool,
    },
    #[command(
        about = "Fetch the request, outcome, clarifications and delivery state",
        after_help = "meatbox get --account=acct_id -- req_id"
    )]
    Get {
        #[arg(help = "Request ID")]
        request_id: RequestId,
    },
    #[command(
        about = "List request summaries",
        after_help = "meatbox list --state open -p demo"
    )]
    List {
        #[arg(long,value_parser=["open","waitingForReply","answered","all"],default_value="all")]
        #[arg(help = "Filter by request state")]
        state: String,
        #[arg(short, long, help = "Select a project by slug, alias or ID")]
        project: Option<String>,
    },
    #[command(
        about = "Search visible requests",
        after_help = "meatbox search 'release build' -p demo"
    )]
    Search {
        #[arg(help = "Text to search for")]
        query: String,
        #[arg(short, long, help = "Select a project by slug, alias or ID")]
        project: Option<String>,
    },
    #[command(
        about = "Replace a revision with a manifest including changeSummary",
        after_help = "meatbox revise req_id --expected-revision 1 --file update.json"
    )]
    Revise {
        #[arg(help = "Request ID")]
        request_id: RequestId,
        #[arg(long, help = "Replace only this revision")]
        expected_revision: u32,
        #[arg(long, help = "Read JSON from a file or - for stdin")]
        file: PathBuf,
        #[arg(long, help = "Send local HTML as plain text source")]
        html_source: bool,
        #[command(flatten)]
        authoring: submit::Authoring,
        #[arg(long, help = "Answer this clarification event with the revision")]
        reply_to_event: Option<EventId>,
    },
    #[command(
        about = "Close a request",
        after_help = "meatbox cancel req_id --base-revision 1 --reason 'No longer needed'"
    )]
    Cancel {
        #[arg(help = "Request ID")]
        request_id: RequestId,
        #[arg(long, help = "Apply only to this revision")]
        base_revision: u32,
        #[arg(long, help = "Explain why the request is closing")]
        reason: String,
        #[arg(long, conflicts_with = "handled_elsewhere")]
        #[arg(help = "Supersede with this request ID")]
        replacement: Option<RequestId>,
        #[arg(long, help = "Mark the request as handled outside Meatbox")]
        handled_elsewhere: bool,
    },
    #[command(
        about = "Answer a clarification",
        after_help = "meatbox reply req_id --event evt_id 'Use the latest build'"
    )]
    Reply {
        #[arg(help = "Request ID")]
        request_id: RequestId,
        #[arg(long, help = "Clarification event ID")]
        event: EventId,
        #[arg(help = "Response text")]
        text: String,
        #[arg(long = "mark-answer", value_name = "N=TEXT", value_parser = mark_answer)]
        #[arg(help = "Answer one mark by its number; repeat for each mark")]
        mark_answers: Vec<MarkAnswer>,
    },
    #[command(
        about = "Ask the publisher for clarification",
        after_help = "meatbox ask-back req_id --base-revision 1 'Which build?'"
    )]
    AskBack {
        #[arg(help = "Request ID")]
        request_id: RequestId,
        #[arg(long, help = "Apply only to this revision")]
        base_revision: u32,
        #[arg(help = "Clarification question")]
        text: String,
    },
    #[command(
        about = "Commit an owner answer",
        after_help = "meatbox answer req_id --choice beta"
    )]
    Answer {
        #[arg(help = "Request ID")]
        request_id: RequestId,
        #[command(flatten)]
        submission: Submission,
        #[arg(
            long,
            requires = "choice",
            help = "Include a note with the selected choice"
        )]
        note: Option<String>,
    },
}

#[derive(Args)]
#[group(required = true, multiple = false)]
pub struct Submission {
    #[arg(long, help = "Read JSON from a file or - for stdin")]
    file: Option<PathBuf>,
    #[arg(long, help = "Select this choice ID")]
    choice: Option<String>,
    #[arg(long, help = "Response text")]
    text: Option<String>,
}

fn mark_answer(raw: &str) -> std::result::Result<MarkAnswer, String> {
    let (number, text) = raw
        .split_once('=')
        .ok_or("use the mark number, then = and the answer")?;
    Ok(MarkAnswer {
        number: number
            .trim()
            .parse()
            .map_err(|_| "start with a mark number")?,
        text: text.into(),
    })
}

pub fn get(client: &Client, id: &RequestId) -> Result<Value> {
    client.get(&format!("/v1/requests/{}", segment(id.as_str())))
}

fn summaries(client: &Client, path: &str, project: Option<String>, state: &str) -> Result<Value> {
    let mut data = client.get(path)?;
    let id = project
        .map(|name| project::resolve(&client.directory()?, &name))
        .transpose()?;
    data["requests"]
        .as_array_mut()
        .ok_or("missing requests")?
        .retain(|r| {
            (state == "all" || r["state"] == state)
                && id.as_ref().is_none_or(|p| r["projectId"] == *p)
        });
    Ok(data)
}

impl Command {
    pub fn execute(self, client: &Client) -> Result<Value> {
        let post = |id: &RequestId, op: &str, data: Value| {
            client.post(&format!("/v1/requests/{}/{op}", segment(id.as_str())), data)
        };
        match self {
            Self::Download {
                request_id,
                digest,
                out,
                force,
            } => download::run(client, request_id, digest, out, force),
            Self::Get { request_id } => get(client, &request_id),
            Self::List { project, state } => summaries(client, "/v1/requests", project, &state),
            Self::Search { project, query } => summaries(
                client,
                &format!("/v1/search?q={}", segment(&query)),
                project,
                "all",
            ),
            Self::Revise {
                request_id,
                expected_revision,
                file,
                html_source,
                authoring,
                reply_to_event,
            } => {
                let current = get(client, &request_id)?;
                let request = &current["request"];
                if request["revision"]["revision"] != expected_revision {
                    return Err(Failure(
                        3,
                        json!({"code":"stale_revision",
                        "currentRevision":request["revision"]["revision"]}),
                    )
                    .into());
                }
                let (replacement, mark_answers, html_warnings) =
                    submit::revision(client, &file, request, &authoring, html_source)?;
                let mut body = json!({"requestId":request_id,"baseRevision":expected_revision,
                    "replacement":replacement});
                if let Some(event) = reply_to_event {
                    body["replyToEventId"] = json!(event);
                }
                if let Some(answers) = mark_answers {
                    body["markAnswers"] = answers;
                }
                post(&request_id, "revisions", body)
                    .map(|receipt| submit::with_warnings(receipt, &html_warnings))
            }
            Self::Cancel {
                request_id,
                base_revision,
                reason,
                replacement,
                handled_elsewhere,
            } => {
                let mut body = json!({"requestId":request_id,"baseRevision":base_revision,
                    "reason":reason,"handledElsewhere":handled_elsewhere});
                if let Some(replacement) = replacement {
                    body["replacementRequestId"] = json!(replacement);
                }
                post(&request_id, "cancel", body)
            }
            Self::Reply {
                request_id,
                event,
                text,
                mark_answers,
            } => {
                let mut body = json!({"text":text});
                if !mark_answers.is_empty() {
                    body["markAnswers"] = json!(mark_answers);
                }
                post(
                    &request_id,
                    &format!("clarifications/{}/reply", segment(event.as_str())),
                    body,
                )
            }
            Self::AskBack {
                request_id,
                base_revision,
                text,
            } => post(
                &request_id,
                "clarifications",
                json!({"requestId":request_id,"baseRevision":base_revision,"text":text,
                    "idempotencyKey":client::idempotency_key()?}),
            ),
            Self::Answer {
                request_id,
                submission,
                note,
            } => {
                let body = if let Some(file) = submission.file {
                    submit::read(&file)?
                } else {
                    let current = get(client, &request_id)?;
                    let answer = if let Some(choice) = submission.choice {
                        let mut answer =
                            json!({"kind":"choice","selectedChoiceId":choice,"scopes":[]});
                        if let Some(note) = note {
                            answer["note"] = json!(note);
                        }
                        answer
                    } else if current["request"]["interaction"]["kind"] == "choice" {
                        json!({"kind":"choice","customResponse":submission.text,"scopes":[]})
                    } else {
                        json!({"kind":"response","text":submission.text,"wrapUp":false})
                    };
                    json!({"requestId":request_id,
                        "baseRevision":current["request"]["revision"]["revision"],
                        "idempotencyKey":client::idempotency_key()?,"answer":answer})
                };
                post(&request_id, "answer", body)
            }
        }
    }
}
