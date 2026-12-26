//! `albedo-model` runs local ONNX text classifiers on the CPU for the daemon.
//! It reads framed requests on standard input and writes framed events on
//! standard output until its input ends. README.md describes the protocol.
//!
//! Input text can hold secrets. It never reaches an error, a log, or standard
//! error: failures are named by a fixed code.

mod model;
mod pool;
mod wire;

use pool::Pool;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;
use wire::{Code, Event, Output, Request};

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
    // SAFETY: no other thread runs yet. The bundled runtime has no telemetry,
    // but ALBEDO_ONNXRUNTIME_LIB can name one that does.
    unsafe { std::env::set_var("ORT_DISABLE_TELEMETRY", "1") };

    let output = Arc::new(Output::stdout());
    let runtime = library().and_then(|path| model::runtime(&path));
    let Some(runtime) = runtime else {
        output.send(&Event::Fatal {
            code: Code::RuntimeMissing,
        });
        return ExitCode::FAILURE;
    };
    output.send(&Event::Ready { protocol: 1 });

    let pool = Pool::new(runtime, output.clone(), options.threads, options.idle);
    let status = serve(&pool, &output);
    // Leave without running the runtime's destructors, which race the models
    // still running on other threads.
    // SAFETY: `_exit` takes a plain status, and every frame is already written.
    unsafe { libc::_exit(status) }
}

/// Handles requests until the input ends. Returns the exit status.
fn serve(pool: &Pool, output: &Output) -> i32 {
    let mut input = std::io::stdin().lock();
    loop {
        match wire::read(&mut input) {
            Ok(None) => return 0,
            Ok(Some(Request::Run(job))) => pool.submit(job),
            Ok(Some(Request::Cancel { id })) => pool.cancel(id),
            Err(_) => {
                output.send(&Event::Fatal {
                    code: Code::InvalidRequest,
                });
                return 1;
            }
        }
    }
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
