use super::*;
use std::io::Read;
use zeroize::Zeroize;

pub const KEYCHAIN_SERVICE: &str = "Meatbox T3 delivery";

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Grant {
    pub(crate) environment_id: String,
    pub(crate) endpoint: String,
    pub(crate) token: String,
    pub(crate) expires_at: i64,
    pub(crate) grant_generation: String,
}

impl Drop for Grant {
    fn drop(&mut self) {
        self.token.zeroize();
    }
}

impl Grant {
    pub fn read(source: impl Read) -> Option<Self> {
        let grant: Self = serde_json::from_reader(source).ok()?;
        let url = url::Url::parse(&grant.endpoint).ok()?;
        let local = url.host_str() == Some("localhost")
            || url.host().is_some_and(|h| match h {
                url::Host::Ipv4(ip) => ip.is_loopback(),
                url::Host::Ipv6(ip) => ip.is_loopback(),
                _ => false,
            });
        let generation = &grant.grant_generation;
        (url.path() == "/mcp"
            && url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none()
            && (url.scheme() == "https" || url.scheme() == "http" && local)
            && !grant.environment_id.is_empty()
            && !grant.token.is_empty()
            && generation.len() == 36
            && generation.bytes().enumerate().all(|(i, c)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    c == b'-'
                } else {
                    c.is_ascii_hexdigit()
                }
            }))
        .then_some(grant)
    }
}

pub type Provider = Arc<dyn Fn(&str) -> std::io::Result<Option<Grant>> + Send + Sync>;

#[cfg(target_os = "linux")]
pub(crate) fn system(_: &str) -> std::io::Result<Option<Grant>> {
    let Some(dir) = std::env::var_os("CREDENTIALS_DIRECTORY") else {
        return Ok(None);
    };
    let file = match std::fs::File::open(PathBuf::from(dir).join("meatbox-t3")) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        result => result?,
    };
    let kind = rustix::fs::fstatfs(&file)?.f_type;
    const TMPFS_MAGIC: u64 = 0x01021994;
    const RAMFS_MAGIC: u64 = 0x858458f6;
    if !matches!(kind as u64, TMPFS_MAGIC | RAMFS_MAGIC) {
        return Err(std::io::ErrorKind::PermissionDenied.into());
    }
    Grant::read(file)
        .map(Some)
        .ok_or(std::io::ErrorKind::InvalidData.into())
}

#[cfg(target_os = "macos")]
pub(crate) fn system(account: &str) -> std::io::Result<Option<Grant>> {
    match (protected_keychain(account), login_keychain(account)) {
        (Ok(protected), Ok(login)) => Ok(protected
            .into_iter()
            .chain(login)
            .max_by_key(|grant| grant.expires_at)),
        (Ok(Some(grant)), Err(_)) | (Err(_), Ok(Some(grant))) => Ok(Some(grant)),
        (Err(error), _) | (_, Err(error)) => Err(error),
    }
}

#[cfg(target_os = "macos")]
fn protected_keychain(account: &str) -> std::io::Result<Option<Grant>> {
    use security_framework::passwords::{generic_password, PasswordOptions};
    let mut options = PasswordOptions::new_generic_password(KEYCHAIN_SERVICE, account);
    options.use_protected_keychain();
    options.set_access_synchronized(Some(false));
    match generic_password(options) {
        Ok(bytes) => Grant::read(zeroize::Zeroizing::new(bytes).as_slice())
            .map(Some)
            .ok_or(std::io::ErrorKind::InvalidData.into()),
        Err(e) if matches!(e.code(), -25300 | -34018) => Ok(None),
        Err(_) => Err(std::io::ErrorKind::PermissionDenied.into()),
    }
}

#[cfg(target_os = "macos")]
fn login_keychain(account: &str) -> std::io::Result<Option<Grant>> {
    const ITEM_NOT_FOUND: i32 = 44;
    let output = std::process::Command::new("/usr/bin/security")
        .args(["find-generic-password", "-s", KEYCHAIN_SERVICE])
        .args(["-a", account, "-w"])
        .output()?;
    let data = zeroize::Zeroizing::new(output.stdout);
    match output.status.code() {
        Some(0) => Grant::read(data.as_slice())
            .map(Some)
            .ok_or(std::io::ErrorKind::InvalidData.into()),
        Some(ITEM_NOT_FOUND) => Ok(None),
        _ => Err(std::io::ErrorKind::PermissionDenied.into()),
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub(crate) fn system(_: &str) -> std::io::Result<Option<Grant>> {
    Ok(None)
}
