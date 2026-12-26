pub const APP_NAME: &str = "Meatbox";
pub const SCHEMA_VERSION: u32 = 1;
pub const DEFAULT_BIND_ADDR: &str = "127.0.0.1:7420";
pub const RELEASE: &str = match option_env!("MEATBOX_RELEASE") {
    Some(release) if !release.is_empty() => release,
    _ => env!("CARGO_PKG_VERSION"),
};

mod answer_payload;
mod answers;
pub mod comparisons;
mod compatibility;
mod decision_request;
mod digest;
mod events;
pub mod html_brief;
mod interaction_spec;
mod lifecycle;
mod markdown;
mod primitives;
mod quality;
mod validate;

pub use answer_payload::*;
pub use answers::validate_answer;
pub use compatibility::*;
pub use decision_request::*;
pub use digest::*;
pub use events::*;
pub use interaction_spec::*;
pub use primitives::*;
pub use quality::{AuthoringDiagnostics, QualityWarning};
pub use validate::*;

pub mod migration;
pub mod routing;
