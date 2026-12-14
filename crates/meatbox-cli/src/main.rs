mod client;
mod project;

use clap::{Args, CommandFactory, Parser, Subcommand, ValueEnum};
use client::{field, Client};
use meatbox_core::DEFAULT_BIND_ADDR;
use meatbox_server::{
    describe_startup, endpoint, parse_bind_addr, Service, ServiceError, Webhooks,
};
use serde_json::{json, Value};
use std::{env, net::SocketAddr, path::PathBuf, process::ExitCode};

type Result<T> = std::result::Result<T, ServiceError>;

#[derive(Parser)]
#[command(name = "meatbox", version)]
struct Cli {
    #[arg(long, global = true)]
    state_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Subcommand)]
enum Command {
    Serve(Serve),
    #[command(subcommand)]
    Pair(Pair),
    Join {
        #[arg(allow_hyphen_values = true)]
        token_or_uri: String,
        #[arg(long, default_value = "meatbox-cli")]
        device_name: String,
    },
    #[command(subcommand)]
    Token(Token),
    #[command(subcommand)]
    Project(project::Project),
    Session,
    EndpointMigrate {
        to_endpoint: String,
        #[arg(long, default_value_t = 86400)]
        ttl_seconds: u64,
    },
}

#[derive(Args)]
struct Serve {
    #[arg(long,default_value=DEFAULT_BIND_ADDR,value_parser=parse_bind_addr)]
    bind: SocketAddr,
    #[arg(long)]
    check: bool,
    #[arg(long)]
    data_dir: Option<PathBuf>,
    #[arg(long)]
    public_url: Option<String>,
    #[arg(long)]
    bootstrap_owner: bool,
    #[arg(long)]
    json_startup: bool,
    #[arg(long)]
    allow_private_webhooks: bool,
}

impl Serve {
    async fn start(self, state: PathBuf) -> Result<()> {
        let url = self
            .public_url
            .unwrap_or_else(|| format!("http://{}", self.bind));
        let url = endpoint::normalize(&url).ok_or("invalid --public-url")?;
        let startup = describe_startup(self.bind);
        if self.check {
            println!("{startup}");
            return Ok(());
        }
        let listener = tokio::net::TcpListener::bind(self.bind).await?;
        let dir = self.data_dir.unwrap_or_else(|| state.join("server"));
        let webhooks = if self.allow_private_webhooks {
            Webhooks::AllowPrivate
        } else {
            Webhooks::PublicOnly
        };
        let service = Service::open(dir, url.clone(), self.bootstrap_owner, webhooks).await?;
        if self.json_startup {
            let mut row = json!({"app":meatbox_core::APP_NAME,
                "schemaVersion":meatbox_core::SCHEMA_VERSION,"endpoint":url});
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
        service.serve(listener).await
    }
}

#[derive(Subcommand)]
enum Pair {
    Create {
        #[command(flatten)]
        grant: Grant,
        #[arg(long, default_value_t = 300)]
        ttl_seconds: u64,
        #[arg(long, alias = "include-short-code")]
        short_code: bool,
    },
    Inspect {
        #[arg(allow_hyphen_values = true)]
        token_or_uri: String,
    },
}

#[derive(Subcommand)]
enum Token {
    Create {
        #[command(flatten)]
        grant: Grant,
        #[arg(long, value_enum, default_value = "json")]
        format: Format,
    },
    List,
    Revoke {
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
    kind: Option<String>,
    #[arg(long)]
    label: Option<String>,
    #[arg(long, short = 'p', conflicts_with = "all_projects")]
    project: Vec<String>,
    #[arg(long)]
    all_projects: bool,
    #[arg(long, value_delimiter = ',')]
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

fn run() -> Result<()> {
    let cli = Cli::parse();
    let Some(command) = cli.command else {
        Cli::command().print_help()?;
        return Ok(());
    };
    let state = cli
        .state_dir
        .or_else(|| env::var_os("MEATBOX_STATE_DIR").map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from(env::var_os("HOME").unwrap_or_default()).join(".meatbox"));
    let client = Client::new(state.clone());
    let output = match command {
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
                return Err("invalid credential ID".into());
            }
            client.post(&format!("/v1/credentials/{id}/revoke"), json!({}))?
        }
        Command::Session => client.get("/v1/session")?,
        Command::Project(command) => command.execute(&client)?,
        Command::EndpointMigrate {
            to_endpoint,
            ttl_seconds,
        } => client.post(
            "/v1/endpoint-migration",
            json!({"toEndpoint":to_endpoint,"ttlSeconds":ttl_seconds}),
        )?,
    };
    println!("{output}");
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            let message = error.to_string();
            let failure = serde_json::from_str::<Value>(&message)
                .unwrap_or_else(|_| json!({"error":message}));
            eprintln!("{failure}");
            ExitCode::FAILURE
        }
    }
}
