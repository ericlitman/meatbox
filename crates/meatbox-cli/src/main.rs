mod client;
mod download;
mod events;
mod hook;
mod install;
mod local;
mod project;
mod requests;
mod routes;
mod serve_config;
mod service;
mod setup;
mod submit;
mod t3_grant;
mod update;
mod workflow_signal;

fn secret_bytes<const N: usize>() -> std::result::Result<[u8; N], getrandom::Error> {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes)?;
    Ok(bytes)
}

use clap::{Args, CommandFactory, Parser, Subcommand, ValueEnum};
use client::{field, Client};
use meatbox_core::{AccountId, ConsumerId, ConversationId, EventId, RequestId, DEFAULT_BIND_ADDR};
use meatbox_harness::AccountStore;
use meatbox_server::{
    describe_startup, endpoint, parse_bind_addr, Service, ServiceError, Webhooks,
};
use serde_json::{json, Value};
use std::{
    env,
    io::{self, IsTerminal, Read},
    net::SocketAddr,
    path::PathBuf,
    process::ExitCode,
    sync::Arc,
    thread,
    time::Duration,
};
use tokio::sync::Notify;

type Result<T> = std::result::Result<T, ServiceError>;

#[derive(Parser)]
#[command(
    name = "meatbox",
    version = meatbox_core::RELEASE,
    about = "Send and resume human decisions",
    after_help = concat!(
        "Examples:\n",
        "  meatbox context\n",
        "  meatbox check --file request.json\n",
        "  meatbox ask --question 'Which build?' --choice a:Alpha --choice b:Beta\n",
        "  meatbox wait req_id --ack",
    )
)]
struct Cli {
    #[arg(long, global = true, help = "T3 environment ID for this thread")]
    t3_environment_id: Option<String>,
    #[arg(long, global = true, help = "T3 thread ID")]
    t3_thread_id: Option<String>,
    #[arg(long, global = true, help = "T3 project ID")]
    t3_project_id: Option<String>,
    #[arg(long, global = true, help = "Store account and server state here")]
    state_dir: Option<PathBuf>,
    #[arg(
        long,
        global = true,
        help = "Use the saved credential for this account ID"
    )]
    account: Option<AccountId>,
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Subcommand)]
enum Command {
    #[command(subcommand)]
    Setup(setup::Setup),
    #[command(about = "Install the Meatbox skill, rule and question hooks for local agents")]
    Install,
    #[command(subcommand, about = "Manage the agent question hooks")]
    Hook(hook::Hook),
    #[command(about = "Remove the unmodified Meatbox skill, rule, hooks and links")]
    Uninstall,
    #[command(flatten)]
    Requests(Box<requests::Command>),
    #[command(flatten)]
    Events(events::Command),
    #[command(flatten)]
    Routes(routes::Command),
    #[command(flatten)]
    Submit(Box<submit::Command>),
    #[command(
        about = "Run the Meatbox service",
        after_help = "meatbox serve --check"
    )]
    Serve(Serve),
    #[command(subcommand)]
    Local(local::Local),
    #[command(subcommand, about = "Create or inspect a pairing offer")]
    Pair(Pair),
    #[command(
        about = "Join an account",
        after_help = "meatbox join -- \"$PAIRING_URI\""
    )]
    Join {
        #[arg(allow_hyphen_values = true, help = "Pairing token or URI")]
        token_or_uri: String,
        #[arg(long, default_value = "meatbox-cli")]
        #[arg(help = "Name this device on the account")]
        device_name: String,
    },
    #[command(subcommand, about = "Manage credentials")]
    Token(Token),
    #[command(subcommand, about = "Manage projects and routing")]
    Project(project::Project),
    #[command(about = "Inspect the current credential and account")]
    Session,
    #[command(about = "Sign an endpoint migration")]
    EndpointMigrate {
        #[arg(help = "New public endpoint URL")]
        to_endpoint: String,
        #[arg(long, default_value_t = 86400, help = "Lifetime in seconds")]
        ttl_seconds: u64,
    },
}

#[derive(Args)]
struct Serve {
    #[arg(long)]
    managed: bool,
    #[arg(long, value_parser=parse_bind_addr)]
    #[arg(help = "Listen on this IP address and port")]
    bind: Option<SocketAddr>,
    #[arg(long, help = "Validate settings and exit without starting the service")]
    check: bool,
    #[arg(long, help = "Stop the service when standard input closes")]
    exit_on_stdin_eof: bool,
    #[arg(long, help = "Store the service database and uploads here")]
    data_dir: Option<PathBuf>,
    #[arg(long, help = "Advertise this service URL to clients")]
    public_url: Option<String>,
    #[arg(long, help = "Issue the initial owner token for a new account")]
    bootstrap_owner: bool,
    #[arg(long, help = "Print startup details and any bootstrap token as JSON")]
    json_startup: bool,
    #[arg(long, help = "Deliver webhooks to private and loopback addresses")]
    allow_private_webhooks: bool,
    #[arg(long, conflicts_with_all=["managed","exit_on_stdin_eof"])]
    #[arg(help = "Read an ephemeral T3 grant from a pipe")]
    t3_grant_stdin: bool,
}

impl Serve {
    async fn start(self, state: PathBuf) -> Result<()> {
        if self.exit_on_stdin_eof && !self.check && io::stdin().is_terminal() {
            return Err(invalid(
                "--exit-on-stdin-eof requires piped stdin, not a terminal",
            ));
        }
        let bind = match self.bind {
            Some(bind) => bind,
            None if self.managed => match std::fs::read_to_string(state.join("managed-bind")) {
                Ok(address) => parse_bind_addr(address.trim()).map_err(invalid)?,
                Err(e) if e.kind() == io::ErrorKind::NotFound => {
                    parse_bind_addr(DEFAULT_BIND_ADDR).map_err(invalid)?
                }
                Err(e) => return Err(e.into()),
            },
            None => parse_bind_addr(DEFAULT_BIND_ADDR).map_err(invalid)?,
        };
        let dir = self.data_dir.unwrap_or_else(|| state.join("server"));
        if self.managed && !self.check && !dir.join("meatbox.sqlite3").exists() {
            eprintln!("Open Meatbox to set up this service.");
            return Ok(());
        }
        let listener = if self.check {
            None
        } else {
            Some(tokio::net::TcpListener::bind(bind).await?)
        };
        let addr = match &listener {
            Some(listener) => listener.local_addr()?,
            None => bind,
        };
        let url = self
            .public_url
            .clone()
            .unwrap_or_else(|| endpoint::inferred(addr));
        let url = endpoint::normalize(&url).ok_or_else(|| invalid("invalid --public-url"))?;
        let startup = describe_startup(addr);
        let mut row = json!({"app":meatbox_core::APP_NAME,
            "schemaVersion":meatbox_core::SCHEMA_VERSION,"endpoint":url});
        let Some(listener) = listener else {
            if self.json_startup {
                println!("{row}");
            } else {
                println!("{startup}");
            }
            return Ok(());
        };
        let webhooks = if self.allow_private_webhooks {
            Webhooks::AllowPrivate
        } else {
            Webhooks::PublicOnly
        };
        let grant = if self.t3_grant_stdin {
            if io::stdin().is_terminal() {
                return Err(invalid("T3 grant requires a pipe"));
            }
            Some(
                meatbox_server::t3_credentials::Grant::read(io::stdin().lock())
                    .ok_or_else(|| invalid("invalid T3 grant"))?,
            )
        } else {
            None
        };
        let service =
            Service::listen_at(dir, self.public_url, addr, self.bootstrap_owner, webhooks).await?;
        let service = match grant {
            Some(grant) => service.with_t3_credentials(Arc::new(move |_| Ok(Some(grant.clone())))),
            None => service,
        };
        let mut endpoints = service.endpoints();
        row["endpoint"] = json!(*endpoints.borrow());
        tokio::spawn(async move {
            loop {
                let _advertisement = local::Advertisement::start(&endpoints.borrow_and_update());
                if endpoints.changed().await.is_err() {
                    break;
                }
            }
        });
        if self.json_startup {
            if let Some(token) = &service.bootstrap_token {
                row["ownerToken"] = json!(token);
            }
            println!("{row}");
        } else {
            println!("{startup}");
            if let Some(token) = &service.bootstrap_token {
                println!("MEATBOX_TOKEN={token}");
            }
        }
        let stdin_closed = Arc::new(Notify::new());
        if self.exit_on_stdin_eof {
            let notify = stdin_closed.clone();
            thread::Builder::new().spawn(move || match read_to_eof(io::stdin().lock()) {
                Ok(()) => notify.notify_one(),
                Err(error) => eprintln!("Standard input: {error}"),
            })?;
        }
        service
            .serve(listener, async move { stdin_closed.notified().await })
            .await
    }
}

fn read_to_eof(mut input: impl Read) -> io::Result<()> {
    let mut buffer = [0; 4096];
    loop {
        match input.read(&mut buffer) {
            Ok(0) => return Ok(()),
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(50));
            }
            Err(error) => return Err(error),
        }
    }
}

#[derive(Subcommand)]
enum Pair {
    #[command(about = "Create a temporary pairing offer")]
    Create {
        #[command(flatten)]
        grant: Grant,
        #[arg(long, default_value_t = 300, help = "Lifetime in seconds")]
        ttl_seconds: u64,
        #[arg(long, alias = "include-short-code")]
        #[arg(help = "Include a short pairing code")]
        short_code: bool,
    },
    #[command(about = "Inspect an offer without joining")]
    Inspect {
        #[arg(allow_hyphen_values = true, help = "Pairing token or URI")]
        token_or_uri: String,
    },
}

#[derive(Subcommand)]
enum Token {
    #[command(about = "Issue a new credential")]
    Create {
        #[command(flatten)]
        grant: Grant,
        #[arg(long, value_enum, default_value = "json")]
        #[arg(help = "Print JSON or shell variable assignments")]
        format: Format,
    },
    #[command(about = "List account credentials")]
    List,
    #[command(about = "Revoke a credential by ID")]
    Revoke {
        #[arg(help = "Credential ID to revoke")]
        id: String,
    },
}

#[derive(Clone, ValueEnum)]
enum Format {
    Json,
    Env,
}

#[derive(Args)]
struct Grant {
    #[arg(long,alias="credential-kind",value_parser=["owner_device","publisher"])]
    #[arg(help = "Choose the credential type")]
    kind: Option<String>,
    #[arg(long, help = "Name the credential")]
    label: Option<String>,
    #[arg(long, short = 'p', conflicts_with = "all_projects")]
    #[arg(help = "Limit access to this project (repeatable)")]
    project: Vec<String>,
    #[arg(long, help = "Grant access to every project")]
    all_projects: bool,
    #[arg(long, value_delimiter = ',')]
    #[arg(help = "Grant one or more comma-separated operations")]
    operation: Vec<String>,
}

impl Grant {
    fn payload(self, client: &Client, default_kind: &str) -> Result<Value> {
        let kind = self.kind.as_deref().unwrap_or(default_kind);
        let mut ids = Vec::new();
        if !self.project.is_empty() {
            let directory = client.directory()?;
            for project in &self.project {
                ids.push(project::resolve(&directory, project)?);
            }
            ids.sort();
            ids.dedup();
        }
        let ops = if self.operation.is_empty() {
            vec![if kind == "publisher" { "publish" } else { "*" }.to_string()]
        } else {
            self.operation
        };
        Ok(
            json!({"credentialKind":kind,"label":self.label.as_deref().unwrap_or(kind),
            "allowedOperations":ops,"allowAllProjects":self.all_projects || ids.is_empty(),
            "allowedProjectIds":ids}),
        )
    }
}

fn run(cli: Cli) -> Result<()> {
    let Some(command) = cli.command else {
        Cli::command().print_help()?;
        return Ok(());
    };
    let state = cli
        .state_dir
        .or_else(|| env::var_os("MEATBOX_STATE_DIR").map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from(env::var_os("HOME").unwrap_or_default()).join(".meatbox"));
    let mut t3 = meatbox_harness::T3HarnessAdapter::from_env();
    t3.t3_thread_id = cli.t3_thread_id.or(t3.t3_thread_id);
    t3.t3_project_id = cli.t3_project_id.or(t3.t3_project_id);
    t3.t3_environment_id = cli.t3_environment_id.or(t3.t3_environment_id);
    let client = Client::new(state.clone(), cli.account, t3);
    let output = match command {
        Command::Setup(settings) => settings.execute(&client)?,
        Command::Install => install::apply(false)?,
        Command::Uninstall => install::apply(true)?,
        Command::Hook(command) => command.execute(&client)?,
        Command::Requests(cmd) => cmd.execute(&client)?,
        Command::Routes(cmd) => cmd.execute(&client)?,
        Command::Submit(cmd) => cmd.execute(&client)?,
        Command::Events(cmd) => return cmd.execute(&client),
        Command::Local(local) => local.initialize(state)?,
        Command::Serve(settings) => {
            return tokio::runtime::Runtime::new()?.block_on(settings.start(state))
        }
        Command::Pair(Pair::Inspect { token_or_uri }) => client.pair(&token_or_uri, None)?,
        Command::Join {
            token_or_uri,
            device_name,
        } => client.pair(&token_or_uri, Some(device_name))?,
        Command::Pair(Pair::Create {
            grant,
            ttl_seconds,
            short_code,
        }) => {
            let mut data = grant.payload(&client, "owner_device")?;
            data["ttlSeconds"] = json!(ttl_seconds);
            data["includeShortCode"] = json!(short_code);
            client.post("/v1/pair/offers", data)?
        }
        Command::Token(Token::Create { grant, format }) => {
            let data = grant.payload(&client, "publisher")?;
            let issued = client.post("/v1/credentials", data)?;
            if matches!(format, Format::Env) {
                for (name, key) in [("MEATBOX_URL", "publicUrl"), ("MEATBOX_TOKEN", "token")] {
                    let value = field(&issued, key)?.replace('\'', "'\"'\"'");
                    println!("{name}='{value}'");
                }
                return Ok(());
            }
            issued
        }
        Command::Token(Token::List) => client.get("/v1/credentials")?,
        Command::Token(Token::Revoke { id }) => {
            if !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
            {
                return Err(invalid("invalid credential ID"));
            }
            client.post(&format!("/v1/credentials/{id}/revoke"), json!({}))?
        }
        Command::Session => client.get("/v1/session")?,
        Command::Project(command) => command.execute(&client)?,
        Command::EndpointMigrate {
            to_endpoint,
            ttl_seconds,
        } => client.migrate(to_endpoint, ttl_seconds)?,
    };
    println!("{output}");
    Ok(())
}

#[derive(Debug)]
struct Failure(u8, Value);

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.1.fmt(f)
    }
}

impl std::error::Error for Failure {}

fn invalid(message: impl std::fmt::Display) -> ServiceError {
    Failure(
        2,
        json!({"code":"invalid_args","message":message.to_string(),
        "hint":"Run meatbox <command> --help for usage."}),
    )
    .into()
}

fn segment(id: &str) -> String {
    url::form_urlencoded::byte_serialize(id.as_bytes()).collect()
}

fn main() -> ExitCode {
    let result = match Cli::try_parse_from(env::args_os()) {
        Ok(cli) => run(cli),
        Err(error) if !error.use_stderr() => {
            print!("{error}");
            Ok(())
        }
        Err(error) => Err(invalid(error.to_string().trim())),
    };
    let Err(error) = result else {
        return ExitCode::SUCCESS;
    };
    if let Some(Failure(exit, body)) = error.downcast_ref::<Failure>() {
        eprintln!("{body}");
        return ExitCode::from(*exit);
    }
    let (exit, code) = match error
        .downcast_ref::<std::io::Error>()
        .map(std::io::Error::kind)
    {
        Some(std::io::ErrorKind::InvalidInput) => (2, "invalid_args"),
        Some(std::io::ErrorKind::AlreadyExists) => (3, "conflict"),
        Some(std::io::ErrorKind::PermissionDenied) => (5, "forbidden"),
        _ => (1, "operation_failed"),
    };
    eprintln!("{}", json!({"code":code,"message":error.to_string()}));
    ExitCode::from(exit)
}
