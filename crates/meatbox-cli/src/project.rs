use super::*;
use meatbox_core::routing::{BindingKind, Directory, Source, Target};
use std::{io::ErrorKind, process::Command as Process};

#[derive(Subcommand)]
pub enum Project {
    Create {
        slug: String,
        #[arg(long)]
        display_name: Option<String>,
        #[arg(long)]
        mark: Option<String>,
    },
    List,
    Alias {
        #[arg(short, long)]
        project: String,
        alias: String,
    },
    Bind {
        #[arg(short, long)]
        project: String,
        #[command(flatten)]
        binding: Binding,
        #[arg(long, requires = "t3_project")]
        environment_id: Option<String>,
        #[arg(long)]
        subtree: Option<String>,
    },
}

#[derive(Args)]
#[group(required = true, multiple = false)]
pub struct Binding {
    #[arg(long)]
    repo: Option<String>,
    #[arg(long)]
    remote: Option<String>,
    #[arg(long)]
    branch: Option<String>,
    #[arg(long)]
    path: Option<String>,
    #[arg(long)]
    workspace: Option<String>,
    #[arg(long, requires = "environment_id")]
    t3_project: Option<String>,
    #[arg(long)]
    here: bool,
}

impl Binding {
    fn identity(self) -> Result<(BindingKind, String)> {
        if self.here {
            let git = match Process::new("git")
                .args(["rev-parse", "--path-format=absolute", "--git-common-dir"])
                .output()
            {
                Err(error) if error.kind() == ErrorKind::NotFound => None,
                output => Some(output?).filter(|git| git.status.success()),
            };
            if let Some(git) = git {
                let path =
                    PathBuf::from(String::from_utf8(git.stdout)?.trim_end_matches(['\r', '\n']))
                        .canonicalize()?;
                return Ok((
                    BindingKind::GitCommonDir,
                    path.to_string_lossy().into_owned(),
                ));
            }
            return Ok((
                BindingKind::ExactPath,
                env::current_dir()?.to_string_lossy().into_owned(),
            ));
        }
        for (kind, value) in [
            (BindingKind::GitRepo, self.repo),
            (BindingKind::GitRemote, self.remote),
            (BindingKind::GitBranch, self.branch),
            (BindingKind::ExactPath, self.path),
            (BindingKind::Workspace, self.workspace),
            (BindingKind::T3Project, self.t3_project),
        ] {
            if let Some(value) = value {
                return Ok((kind, value));
            }
        }
        Err("missing binding".into())
    }
}

pub fn resolve(directory: &Directory, name: &str) -> Result<String> {
    directory
        .resolve(
            Target {
                explicit: Some(name),
                ..Default::default()
            },
            |_| true,
        )
        .map(|choice| choice.project_id)
        .map_err(|error| json!(error).to_string().into())
}

impl Project {
    pub fn execute(self, client: &Client) -> Result<Value> {
        match self {
            Self::Create {
                slug,
                display_name,
                mark,
            } => client.post(
                "/v1/projects",
                json!({"slug":slug,"displayName":display_name,"mark":mark}),
            ),
            Self::List => client.get("/v1/projects"),
            Self::Alias { project, alias } => {
                let id = resolve(&client.directory()?, &project)?;
                client.post(
                    &format!("/v1/projects/{id}/aliases"),
                    json!({"alias":alias}),
                )
            }
            Self::Bind {
                project,
                binding,
                environment_id,
                subtree,
            } => {
                let id = resolve(&client.directory()?, &project)?;
                let (kind, value) = binding.identity()?;
                let source = Source {
                    kind,
                    value,
                    environment_id,
                    subtree_rel_path: subtree,
                };
                client.post(&format!("/v1/projects/{id}/bindings"), json!(source))
            }
        }
    }
}
