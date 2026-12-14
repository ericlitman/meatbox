use meatbox_core::DEFAULT_BIND_ADDR;
use meatbox_server::{describe_startup, ServerConfig};
use std::{env, process::ExitCode};

const USAGE: &str =
    "Usage: meatbox [--help | --version | serve --help | serve --check [--bind <addr>]]";
const SERVE_USAGE: &str = "Usage: meatbox serve --check [--bind <addr>]\n\
     Validate the bind address without starting a server.";

fn main() -> ExitCode {
    let args: Vec<_> = env::args().skip(1).collect();
    let args: Vec<_> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        [] | ["--help"] => println!("{USAGE}"),
        ["--version"] => println!("meatbox {}", env!("CARGO_PKG_VERSION")),
        ["serve", "--help"] => println!("{SERVE_USAGE}"),
        ["serve", "--check"] => return check(DEFAULT_BIND_ADDR),
        ["serve", "--check", "--bind", addr] => return check(addr),
        _ => {
            eprintln!("{USAGE}");
            return ExitCode::from(2);
        }
    }
    ExitCode::SUCCESS
}

fn check(bind_addr: &str) -> ExitCode {
    match describe_startup(&ServerConfig { bind_addr }) {
        Ok(description) => {
            println!("{description}");
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("Invalid --bind '{bind_addr}': {error}");
            ExitCode::from(2)
        }
    }
}
