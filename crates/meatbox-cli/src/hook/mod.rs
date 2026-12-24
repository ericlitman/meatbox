mod check;
pub mod settings;

use super::*;
use clap::Subcommand;
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fs, io::Write, os::unix::fs::PermissionsExt, path::PathBuf};

#[derive(Subcommand)]
pub enum Hook {
    #[command(about = "Turn the agent question hooks off")]
    Off,
    #[command(about = "Turn the agent question hooks on")]
    On,
    #[command(about = "Show the agent question hook status")]
    Status,
    #[command(hide = true)]
    Check {
        #[arg(long, hide = true, conflicts_with = "antigravity")]
        claude: bool,
        #[arg(long, hide = true, conflicts_with = "claude")]
        antigravity: bool,
    },
}

#[derive(Serialize, Deserialize, Default, Clone)]
#[serde(rename_all = "camelCase")]
pub(crate) struct HookState {
    pub disabled: bool,
    #[serde(default, rename = "claude", skip_serializing_if = "Option::is_none")]
    pub legacy_stop: Option<settings::Edit>,
    #[serde(default)]
    pub hooks: BTreeMap<settings::Harness, settings::Edit>,
}

pub(crate) fn state_path() -> Option<PathBuf> {
    env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/share/meatbox/hook.json"))
}

pub(crate) fn log_path() -> Option<PathBuf> {
    env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/share/meatbox/hook.log"))
}

pub(crate) fn load_state() -> HookState {
    state_path()
        .and_then(|path| fs::read(path).ok())
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

pub(crate) fn save_state(state: &HookState) -> io::Result<()> {
    let Some(path) = state_path() else {
        return Ok(());
    };
    let Some(parent) = path.parent() else {
        return Ok(());
    };
    fs::create_dir_all(parent)?;
    let mut file = tempfile::NamedTempFile::new_in(parent)?;
    file.as_file_mut()
        .set_permissions(fs::Permissions::from_mode(0o600))?;
    file.write_all(&serde_json::to_vec(state).map_err(io::Error::other)?)?;
    file.as_file().sync_all()?;
    file.persist(&path).map_err(|error| error.error)?;
    Ok(())
}

pub(crate) fn log_event(agent: &str, outcome: &str, reason: &str) {
    let Some(path) = log_path() else { return };
    let Some(parent) = path.parent() else { return };
    if fs::create_dir_all(parent).is_err() {
        return;
    }
    let row = json!({"ts": time::OffsetDateTime::now_utc().format(&time::format_description::well_known::Rfc3339).ok(), "agent":agent, "outcome":outcome, "reason":reason});
    if let Ok(mut file) = fs::OpenOptions::new().create(true).append(true).open(&path) {
        let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
        let _ = writeln!(file, "{row}");
    }
}

impl Hook {
    pub fn execute(self, client: &Client) -> Result<Value> {
        match self {
            Self::Off => settings::remove(true),
            Self::On => settings::enable(),
            Self::Status => Ok(settings::status()),
            Self::Check {
                claude,
                antigravity,
            } => {
                let harness = match (claude, antigravity) {
                    (true, _) => settings::Harness::Claude,
                    (_, true) => settings::Harness::Antigravity,
                    _ => return Err(invalid("hook check requires --claude or --antigravity")),
                };
                Ok(check::run(harness, client))
            }
        }
    }
}
