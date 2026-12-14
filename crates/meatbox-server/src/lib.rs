use meatbox_core::{APP_NAME, SCHEMA_VERSION};
use std::{
    io::{self, BufRead, BufReader, Write},
    net::{SocketAddr, TcpListener, TcpStream},
    time::Duration,
};

pub fn parse_bind_addr(address: &str) -> Result<SocketAddr, &'static str> {
    address
        .parse::<SocketAddr>()
        .ok()
        .filter(|addr| addr.port() != 0)
        .ok_or("expected an IP address and port from 1 to 65535")
}

pub fn describe_startup(addr: SocketAddr) -> String {
    format!("{APP_NAME} schema {SCHEMA_VERSION} at http://{addr}")
}

pub fn serve(listener: &TcpListener) -> io::Result<()> {
    let endpoint = format!("http://{}", listener.local_addr()?);
    for stream in listener.incoming().flatten() {
        let _ = respond(stream, &endpoint);
    }
    Ok(())
}

fn respond(mut stream: TcpStream, endpoint: &str) -> io::Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    let mut lines = BufReader::new(&stream).lines();
    let request_line = lines.next().transpose()?.unwrap_or_default();
    for line in lines {
        if line?.is_empty() {
            break;
        }
    }

    let mut request = request_line.split_whitespace();
    let (status, body) = match (request.next(), request.next()) {
        (Some("GET"), Some("/health")) => (
            "200 OK",
            format!(
                r#"{{"app":"{APP_NAME}","schemaVersion":{SCHEMA_VERSION},"endpoint":"{endpoint}"}}"#
            ),
        ),
        (Some("GET"), _) => ("404 Not Found", String::new()),
        _ => ("405 Method Not Allowed", String::new()),
    };
    write!(
        stream,
        "HTTP/1.1 {status}\r\nAllow: GET\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use io::Read;
    use std::thread;

    #[test]
    fn bind_addresses() {
        for (address, expected) in [
            (meatbox_core::DEFAULT_BIND_ADDR, Some("127.0.0.1:7420")),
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

    #[test]
    fn default_startup() {
        let addr = parse_bind_addr(meatbox_core::DEFAULT_BIND_ADDR).unwrap();
        assert_eq!(
            describe_startup(addr),
            "Meatbox schema 1 at http://127.0.0.1:7420"
        );
    }

    #[test]
    fn requests() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        thread::spawn(move || serve(&listener));

        for (request, status, body) in [
            (
                "GET /health",
                "200 OK",
                format!(r#"{{"app":"Meatbox","schemaVersion":1,"endpoint":"http://{addr}"}}"#),
            ),
            ("GET /missing", "404 Not Found", String::new()),
            ("POST /health", "405 Method Not Allowed", String::new()),
        ] {
            let mut stream = TcpStream::connect(addr).unwrap();
            write!(stream, "{request} HTTP/1.1\r\nHost: {addr}\r\n\r\n").unwrap();
            let mut response = String::new();
            stream.read_to_string(&mut response).unwrap();
            assert!(
                response.starts_with(&format!("HTTP/1.1 {status}\r\n")),
                "{request}: {response}"
            );
            assert!(response.ends_with(&format!("\r\n\r\n{body}")), "{request}");
        }
    }
}
