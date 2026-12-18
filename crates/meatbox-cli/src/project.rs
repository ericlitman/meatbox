use super::*;
use meatbox_core::routing::{BindingKind, Directory, Source, Target};
use meatbox_harness::HarnessContext;
use std::{
    path::Path,
    process::{Command as Process, Stdio},
};

#[derive(Subcommand)]
pub enum Project {
    #[command(about = "Create a project")]
    Create {
        #[arg(help = "Unique project slug")]
        slug: String,
        #[arg(long, help = "Name to display in the inbox")]
        display_name: Option<String>,
        #[arg(long, help = "Project mark to display")]
        mark: Option<String>,
    },
    #[command(about = "List available projects")]
    List,
    #[command(about = "Add another name for a project")]
    Alias {
        #[arg(short, long, help = "Select a project by slug, alias or ID")]
        project: String,
        #[arg(help = "Additional name for the project")]
        alias: String,
    },
    #[command(about = "Select a project automatically from a workspace or repository")]
    Bind {
        #[arg(short, long, help = "Select a project by slug, alias or ID")]
        project: String,
        #[command(flatten)]
        binding: Binding,
        #[arg(long)]
        #[arg(help = "T3 environment containing the project")]
        environment_id: Option<String>,
        #[arg(long, help = "Restrict the binding to this repository-relative path")]
        subtree: Option<String>,
    },
}

#[derive(Args)]
#[group(required = true, multiple = false)]
pub struct Binding {
    #[arg(long, help = "Match this Git repository root")]
    repo: Option<String>,
    #[arg(long, help = "Match this Git remote URL")]
    remote: Option<String>,
    #[arg(long, help = "Match this Git branch")]
    branch: Option<String>,
    #[arg(long, help = "Match this exact directory")]
    path: Option<String>,
    #[arg(long, help = "Match this workspace path")]
    workspace: Option<String>,
    #[arg(long, requires = "environment_id", help = "Match this T3 project ID")]
    t3_project: Option<String>,
    #[arg(long, help = "Bind the current Git repository or directory")]
    here: bool,
}

impl Binding {
    fn identity(self) -> Result<(BindingKind, String)> {
        if self.here {
            let cwd = env::current_dir()?;
            return Ok(match common_dir(&cwd)? {
                Some(dir) => (BindingKind::GitCommonDir, dir.display().to_string()),
                None => (BindingKind::ExactPath, cwd.display().to_string()),
            });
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
        .map_err(|error| Failure(2, json!(error)).into())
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

fn common_dir(cwd: &Path) -> Result<Option<PathBuf>> {
    let Ok(output) = Process::new("git")
        .current_dir(cwd)
        .args(["rev-parse", "--path-format=absolute", "--git-common-dir"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    else {
        return Ok(None);
    };
    if !output.status.success() {
        return Ok(None);
    }
    let dir = String::from_utf8(output.stdout)
        .map_err(|_| invalid("Git reported a common directory that is not UTF-8"))?;
    Ok(PathBuf::from(dir.trim_end_matches(['\r', '\n']))
        .canonicalize()
        .ok())
}

pub fn repo(cwd: &Path) -> Option<&Path> {
    cwd.ancestors().find(|p| p.join(".git").exists())
}

pub fn select(
    directory: &Directory,
    ctx: &HarnessContext,
    explicit: Option<&str>,
    name: Option<&str>,
    permission: bool,
) -> std::result::Result<meatbox_core::routing::Project, Failure> {
    let cwd = &ctx.workspace_path;
    let root = repo(cwd);
    let subtree = root
        .and_then(|p| cwd.strip_prefix(p).ok())
        .map(|p| p.display().to_string());
    let mut sources = Vec::new();
    for (kind, value) in [
        (BindingKind::ExactPath, Some(cwd.display().to_string())),
        (BindingKind::Workspace, Some(cwd.display().to_string())),
        (BindingKind::GitRepo, root.map(|p| p.display().to_string())),
        (
            BindingKind::GitCommonDir,
            common_dir(cwd)
                .map_err(|e| Failure(2, json!({"code":"invalid_args","message":e.to_string()})))?
                .map(|p| p.display().to_string()),
        ),
        (BindingKind::GitRemote, ctx.repo_remote.clone()),
        (BindingKind::GitBranch, ctx.branch.clone()),
    ] {
        if let Some(value) = value {
            sources.push(Source {
                environment_id: if kind == BindingKind::GitCommonDir {
                    ctx.environment_id.clone()
                } else {
                    None
                },
                kind,
                value,
                subtree_rel_path: subtree.clone(),
            });
        }
    }
    for value in &ctx.project_hints {
        sources.push(Source {
            kind: BindingKind::T3Project,
            value: value.clone(),
            environment_id: ctx.environment_id.clone(),
            subtree_rel_path: subtree.clone(),
        });
    }
    let choice = directory
        .resolve(
            Target {
                explicit,
                project: name,
                permission,
                sources: &sources,
                ..Default::default()
            },
            |_| true,
        )
        .map_err(|e| Failure(2, json!(e)))?;
    directory
        .projects
        .iter()
        .find(|p| p.project_id == choice.project_id)
        .cloned()
        .ok_or_else(|| Failure(2, json!({"code":"project_unknown"})))
}
