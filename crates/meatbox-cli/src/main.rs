use meatbox_core::DEFAULT_BIND_ADDR;
use meatbox_server::{describe_startup, parse_bind_addr};
use std::{env, net::TcpListener, process::ExitCode};

const USAGE: &str =
    "Usage: meatbox [--help | --version | serve --help | serve [--check] [--bind <addr>]]";
const SERVE_USAGE: &str = "Usage: meatbox serve [--check] [--bind <addr>]\n\
     Serve GET /health on the bind address, or only validate the address with --check.";

fn main() -> ExitCode {
    let args: Vec<_> = env::args().skip(1).collect();
    let args: Vec<_> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        [] | ["--help"] => println!("{USAGE}"),
        ["--version"] => println!("meatbox {}", env!("CARGO_PKG_VERSION")),
        ["serve", "--help"] => println!("{SERVE_USAGE}"),
        ["serve"] => return serve(DEFAULT_BIND_ADDR),
        ["serve", "--bind", addr] => return serve(addr),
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
    match parse_bind_addr(bind_addr) {
        Ok(addr) => {
            println!("{}", describe_startup(addr));
            ExitCode::SUCCESS
        }
        Err(error) => invalid_bind(bind_addr, error),
    }
}

fn serve(bind_addr: &str) -> ExitCode {
    let addr = match parse_bind_addr(bind_addr) {
        Ok(addr) => addr,
        Err(error) => return invalid_bind(bind_addr, error),
    };
    let served = TcpListener::bind(addr).and_then(|listener| {
        println!("{}", describe_startup(listener.local_addr()?));
        meatbox_server::serve(&listener)
    });
    if let Err(error) = served {
        eprintln!("Cannot serve on {addr}: {error}");
    }
    ExitCode::FAILURE
}

fn invalid_bind(bind_addr: &str, error: &str) -> ExitCode {
    eprintln!("Invalid --bind '{bind_addr}': {error}");
    ExitCode::from(2)
}
