use meatbox_core::{parse_bind_addr, APP_NAME, SCHEMA_VERSION};

pub struct ServerConfig<'a> {
    pub bind_addr: &'a str,
}

pub fn describe_startup(config: &ServerConfig<'_>) -> Result<String, &'static str> {
    let addr = parse_bind_addr(config.bind_addr)?;
    Ok(format!(
        "{APP_NAME} schema {SCHEMA_VERSION} at http://{addr}"
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_startup() {
        let config = ServerConfig {
            bind_addr: meatbox_core::DEFAULT_BIND_ADDR,
        };
        assert_eq!(
            describe_startup(&config).unwrap(),
            "Meatbox schema 1 at http://127.0.0.1:7420"
        );
    }
}
