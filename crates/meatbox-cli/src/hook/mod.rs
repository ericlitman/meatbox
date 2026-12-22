mod claude;
mod judge;
pub mod settings;

use super::*;
use clap::Subcommand;
use serde::{Deserialize, Serialize};
use std::{fs, io::Write, os::unix::fs::PermissionsExt, path::PathBuf, time::Instant};

#[derive(Subcommand)]
pub enum Hook {
    #[command(about = "Turn the Claude Code question check off")]
    Off,
    #[command(about = "Turn the Claude Code question check on")]
    On,
    #[command(about = "Show the Claude Code question check status")]
    Status,
    #[command(hide = true)]
    Check {
        #[arg(long, hide = true)]
        claude: bool,
    },
}

#[derive(Serialize, Deserialize, Default, Clone)]
#[serde(rename_all = "camelCase")]
pub(crate) struct HookState {
    pub disabled: bool,
    pub first_notice_shown: bool,
    #[serde(default)]
    pub claude: Option<settings::ClaudeState>,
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

pub(crate) fn log_event(outcome: &str, reason: &str) {
    let Some(path) = log_path() else { return };
    let Some(parent) = path.parent() else { return };
    if fs::create_dir_all(parent).is_err() {
        return;
    }
    let row = json!({"ts": time::OffsetDateTime::now_utc().format(&time::format_description::well_known::Rfc3339).ok(), "agent":"claude", "outcome":outcome, "reason":reason});
    if let Ok(mut file) = fs::OpenOptions::new().create(true).append(true).open(&path) {
        let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
        let _ = writeln!(file, "{row}");
    }
}

impl Hook {
    pub fn execute(self, client: &Client) -> Result<Value> {
        match self {
            Self::Off => {
                let mut state = load_state();
                state.disabled = true;
                let result = settings::remove(true);
                save_state(&state)?;
                result.map(|mut value| {
                    value["disabled"] = json!(true);
                    value
                })
            }
            Self::On => {
                let mut state = load_state();
                state.disabled = false;
                save_state(&state)?;
                settings::ensure_installed(true)
            }
            Self::Status => Ok(settings::status()),
            Self::Check { claude } => {
                if !claude {
                    return Err(invalid("hook check requires --claude"));
                }
                Ok(claude::check(client))
            }
        }
    }
}
