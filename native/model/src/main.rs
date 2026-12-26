//! `albedo-model` runs local ONNX text classifiers on the CPU for the daemon.
//! It reads framed requests on standard input and writes framed events on
//! standard output until its input ends. README.md describes the protocol.
//!
//! Input text can hold secrets. It never reaches an error, a log, or standard
//! error: failures are named by a fixed code.

#![forbid(unsafe_code)]

mod model;
mod pool;
mod wire;

use pool::{Pool, Shared};
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::Duration;
use wire::{Code, Event, Input, Output, Request};

const USAGE: &str = "usage: albedo-model [--threads N] [--idle-seconds N]";
const MAX_DEFAULT_THREADS: usize = 4;
const DEFAULT_IDLE: Duration = Duration::from_secs(300);

struct Options {
    threads: usize,
    idle: Duration,
}

fn main() -> ExitCode {
    let Some(options) = options(std::env::args().skip(1)) else {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    };
    // A panic message can quote the text that caused it.
    std::panic::set_hook(Box::new(|info| {
        if let Some(at) = info.location() {
            eprintln!("albedo-model: panic at {}:{}", at.file(), at.line());
        }
    }));
    let (inputs, received) = channel();
    let output = Output::stdout(inputs.clone());
    let runtime = library().and_then(|path| model::runtime(&path));
    let Some(runtime) = runtime else {
        output.send(&Event::Fatal {
            code: Code::RuntimeMissing,
        });
        return ExitCode::FAILURE;
    };
    output.send(&Event::Ready { protocol: 1 });

    let stdin = inputs.clone();
    std::thread::spawn(move || read(&stdin));
    let shared = Shared::new(runtime, output, inputs, options.threads, options.idle);
    // The scope waits for every model thread, so no model is running when the
    // runtime's own cleanup starts.
    std::thread::scope(|scope| {
        let pool = Pool::new(scope, &shared);
        serve(&pool, &received)
    })
}

/// Reads requests until the input ends or breaks the protocol. This thread can
/// wait in a read forever, so nothing waits for it.
fn read(inputs: &Sender<Input>) {
    let mut stdin = std::io::stdin().lock();
    loop {
        let input = match wire::read(&mut stdin) {
            Ok(Some(request)) => Input::Request(request),
            Ok(None) => Input::Ended,
            Err(_) => Input::Invalid,
        };
        let last = !matches!(input, Input::Request(_));
        if inputs.send(input).is_err() || last {
            return;
        }
    }
}

/// Handles requests until there is a reason to stop.
fn serve(pool: &Pool, inputs: &Receiver<Input>) -> ExitCode {
    for input in inputs {
        match input {
            Input::Request(Request::Run(job)) => pool.submit(job),
            Input::Request(Request::Cancel { id }) => pool.cancel(id),
            Input::Ended => return ExitCode::SUCCESS,
            Input::OutputClosed => return ExitCode::FAILURE,
            // Stopping gives back all memory. The allocator would keep much of
            // what the model used.
            Input::Idle if pool.is_empty() => return ExitCode::SUCCESS,
            Input::Idle => (),
            Input::Invalid => {
                pool.send(&Event::Fatal {
                    code: Code::InvalidRequest,
                });
                return ExitCode::FAILURE;
            }
        }
    }
    ExitCode::SUCCESS
}

fn options(mut args: impl Iterator<Item = String>) -> Option<Options> {
    let cores = std::thread::available_parallelism().map_or(1, usize::from);
    let mut options = Options {
        threads: cores.min(MAX_DEFAULT_THREADS),
        idle: DEFAULT_IDLE,
    };
    while let Some(name) = args.next() {
        let value: u32 = args.next()?.parse().ok()?;
        match name.as_str() {
            "--threads" if value > 0 => options.threads = value as usize,
            "--idle-seconds" => options.idle = Duration::from_secs(value.into()),
            _ => return None,
        }
    }
    Some(options)
}

/// The ONNX Runtime library: `ALBEDO_ONNXRUNTIME_LIB`, or the one installed
/// beside this executable as `../lib/onnxruntime`.
fn library() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("ALBEDO_ONNXRUNTIME_LIB") {
        return Some(path.into());
    }
    let executable = std::env::current_exe().ok()?.canonicalize().ok()?;
    let name = format!("libonnxruntime{}", std::env::consts::DLL_SUFFIX);
    Some(
        executable
            .parent()?
            .parent()?
            .join("lib/onnxruntime")
            .join(name),
    )
}
