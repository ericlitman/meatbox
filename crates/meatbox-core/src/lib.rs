use std::net::SocketAddr;

pub const APP_NAME: &str = "Meatbox";
pub const SCHEMA_VERSION: u32 = 1;
pub const DEFAULT_BIND_ADDR: &str = "127.0.0.1:7420";

pub fn parse_bind_addr(address: &str) -> Result<SocketAddr, &'static str> {
    address
        .parse::<SocketAddr>()
        .ok()
        .filter(|addr| addr.port() != 0)
        .ok_or("expected an IP address and port from 1 to 65535")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bind_addresses() {
        for (address, expected) in [
            (DEFAULT_BIND_ADDR, Some("127.0.0.1:7420")),
            ("[::1]:65535", Some("[::1]:65535")),
            ("localhost:7420", None),
            ("127.0.0.1", None),
            ("127.0.0.1:0", None),
            ("127.0.0.1:65536", None),
        ] {
            let parsed = parse_bind_addr(address).ok().map(|addr| addr.to_string());
            assert_eq!(parsed.as_deref(), expected, "{address}");
        }
    }
}
