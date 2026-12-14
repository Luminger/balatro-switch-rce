//! `loverce`: talk to a running launcher from a PC.
//!
//! Every command opens the launcher's unauthenticated RPC port. Nothing here
//! retries a request: one that loses its connection is reported, not resent.

mod archive;
mod encoding;
mod install;
mod kit;
mod logs;
mod run;
mod stage;
mod status;

use std::process::ExitCode;
use std::time::Duration;

use clap::{Args, Parser, Subcommand, ValueEnum};
use loverce_proto::{Client, Error, Session, Target, DEFAULT_PORT};

#[derive(Parser)]
#[command(name = "loverce", version, about, long_about = None)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Run Lua on the console: a chunk, a file, or a payload
    Run(run::RunArgs),
    /// Show what is running: build, image, state and clients
    Status(status::StatusArgs),
    /// Print the launcher's log and keep following it
    Logs(logs::LogsArgs),
    /// Load Lua modules into a running Lua state, until the title restarts
    Stage(stage::StageArgs),
    /// List the accounts this title has a save for, and which one is running
    Slots(install::SlotsArgs),
    /// Write a save archive into ANOTHER account's save for this title
    Install(install::InstallArgs),
}

/// Where the console is.
#[derive(Args)]
pub struct Connection {
    /// The console's address, as its status bar shows it
    pub host: String,
    /// RPC port
    #[arg(short, long, default_value_t = DEFAULT_PORT)]
    pub port: u16,
    /// Seconds to wait for the connection and for each reply
    #[arg(short = 't', long, default_value_t = 15.0)]
    pub timeout: f64,
}

impl Connection {
    /// A client for the current protocol that waits at least `seconds` for
    /// each reply. This is what a command uses unless it has to recognise
    /// an older launcher.
    pub fn client(&self, seconds: f64) -> Client {
        Client::new(self.host.clone(), self.port, self.wait(seconds))
    }

    /// For finding out what is running and for updating it, where the
    /// launcher may be a release from before the current protocol: find out
    /// which one it speaks first.
    pub fn session(&self, seconds: f64) -> Result<Session, Failure> {
        Ok(Session::open(&self.host, self.port, self.wait(seconds))?)
    }

    fn wait(&self, seconds: f64) -> Duration {
        Duration::from_secs_f64(seconds.max(self.timeout))
    }
}

/// Which Lua state runs something.
#[derive(Clone, Copy, ValueEnum)]
pub enum State {
    /// The launcher's own state: its table, the console, the native bridge
    Main,
    /// The RPC worker: its own thread, unaffected by a busy main thread
    Worker,
}

impl From<State> for Target {
    fn from(state: State) -> Target {
        match state {
            State::Main => Target::Main,
            State::Worker => Target::Worker,
        }
    }
}

/// Why a command did not succeed.
pub enum Failure {
    /// The console answered with an error, or the connection failed.
    Protocol(Error),
    /// The command refused, or something on this side is wrong.
    Refused(String),
}

impl From<Error> for Failure {
    fn from(error: Error) -> Self {
        Failure::Protocol(error)
    }
}

impl From<String> for Failure {
    fn from(message: String) -> Self {
        Failure::Refused(message)
    }
}

impl From<&str> for Failure {
    fn from(message: &str) -> Self {
        Failure::Refused(message.to_string())
    }
}

pub type Outcome = Result<(), Failure>;

fn main() -> ExitCode {
    let cli = Cli::parse();
    let outcome = match cli.command {
        Command::Run(args) => run::run(args),
        Command::Status(args) => status::status(args),
        Command::Logs(args) => logs::logs(args),
        Command::Stage(args) => stage::stage(args),
        Command::Slots(args) => install::slots(args),
        Command::Install(args) => install::install(args),
    };
    match outcome {
        Ok(()) => ExitCode::SUCCESS,
        Err(Failure::Refused(message)) => {
            eprintln!("{message}");
            ExitCode::from(1)
        }
        Err(Failure::Protocol(error @ Error::Rpc { .. })) => {
            eprintln!("{error}");
            if let Error::Rpc {
                data: Some(data), ..
            } = &error
            {
                match data.as_str() {
                    Some(text) => eprintln!("{text}"),
                    None => eprintln!("{}", serde_json::to_string_pretty(data).unwrap_or_default()),
                }
            }
            ExitCode::from(1)
        }
        Err(Failure::Protocol(error)) => {
            eprintln!("transport error (request NOT re-sent): {error}");
            // A launcher from release v1.0.0 or v1.1.0 reads until the
            // sender closes, so to this protocol it simply never answers.
            if error.to_string().starts_with("no reply within") {
                eprintln!(
                    "if this launcher is release v1.0.0 or v1.1.0 (`loverce status` tells), \
                     update it first with `loverce slots` and `loverce install`"
                );
            }
            ExitCode::from(2)
        }
    }
}
