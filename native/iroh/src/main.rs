#[cfg(target_family = "wasm")]
fn main() {}

#[cfg(not(target_family = "wasm"))]
mod companion;

#[cfg(not(target_family = "wasm"))]
mod desktop;

#[cfg(not(target_family = "wasm"))]
mod nearest;

#[cfg(not(target_family = "wasm"))]
mod routes;

#[cfg(test)]
mod frame_selectors;

#[cfg(all(test, not(target_family = "wasm")))]
mod property;

#[cfg(not(target_family = "wasm"))]
#[tokio::main]
async fn main() -> std::process::ExitCode {
    let mut args = std::env::args_os().skip(1);
    let result = match args.next().as_deref() {
        Some(mode) if mode == "relay" => return check_relay(&args.collect::<Vec<_>>()),
        Some(mode) if mode == "web" => return check_web(&args.collect::<Vec<_>>()),
        Some(mode) if mode == "nearest" => return nearest(&args.collect::<Vec<_>>()).await,
        Some(mode) if mode == "desktop" => match args.next() {
            None => desktop::run().await,
            Some(_) => Err("usage: albedo-iroh desktop".into()),
        },
        Some(mode) if mode == "mesh" => albedo_iroh::mesh::run(&args.collect::<Vec<_>>()).await,
        _ => companion::run().await,
    };
    match result {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("albedo-iroh: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}

/// The refusal status of `albedo-iroh relay` and `albedo-iroh web`, distinct from the status 1 that
/// every other failure exits with, so the daemon can tell a relay this parser
/// refuses from a helper that could not answer.
#[cfg(not(target_family = "wasm"))]
const RELAY_REFUSED: u8 = 65;

/// `albedo-iroh relay <value>` prints the relay as `serve --relay` would use
/// it and exits zero, or exits with `RELAY_REFUSED` when `serve` would refuse
/// it. The daemon asks this before it saves a relay.
#[cfg(not(target_family = "wasm"))]
fn check_relay(args: &[std::ffi::OsString]) -> std::process::ExitCode {
    let [value] = args else {
        eprintln!("usage: albedo-iroh relay <HTTPS origin>");
        return std::process::ExitCode::FAILURE;
    };
    match value.to_str().map(albedo_iroh::canonical_relay) {
        Some(Ok(relay)) => {
            println!("{relay}");
            std::process::ExitCode::SUCCESS
        }
        Some(Err(error)) => {
            eprintln!("albedo-iroh: {error}");
            std::process::ExitCode::from(RELAY_REFUSED)
        }
        None => {
            eprintln!("albedo-iroh: the relay is not UTF-8");
            std::process::ExitCode::from(RELAY_REFUSED)
        }
    }
}

/// `albedo-iroh web <value>` exits zero when a browser can open `value` as an
/// invitation's web address, and with `RELAY_REFUSED` when it cannot
/// (`albedo_iroh::check_web_address`). It prints nothing on success. The
/// daemon asks this before it uses a web address.
#[cfg(not(target_family = "wasm"))]
fn check_web(args: &[std::ffi::OsString]) -> std::process::ExitCode {
    let [value] = args else {
        eprintln!("usage: albedo-iroh web <URL>");
        return std::process::ExitCode::FAILURE;
    };
    match value.to_str().map(albedo_iroh::check_web_address) {
        Some(Ok(())) => std::process::ExitCode::SUCCESS,
        Some(Err(_)) | None => std::process::ExitCode::from(RELAY_REFUSED),
    }
}

/// `albedo-iroh nearest <relay>...` prints the candidate relay this computer
/// connects to first, in the spelling `albedo-iroh relay` writes, and exits
/// zero (`nearest::measure`). It exits with `RELAY_REFUSED` when a candidate
/// is not a relay `serve` would use, and with status 1 when no candidate
/// connects in time. The daemon asks this
/// when it chooses a relay automatically.
#[cfg(not(target_family = "wasm"))]
async fn nearest(args: &[std::ffi::OsString]) -> std::process::ExitCode {
    let Some(values) = args
        .iter()
        .map(|arg| arg.to_str())
        .collect::<Option<Vec<_>>>()
    else {
        eprintln!("albedo-iroh: a relay is not UTF-8");
        return std::process::ExitCode::from(RELAY_REFUSED);
    };
    let candidates = match nearest::candidates(&values) {
        Ok(candidates) => candidates,
        Err(error) => {
            eprintln!("usage: albedo-iroh nearest <HTTPS origin>...: {error}");
            return std::process::ExitCode::from(RELAY_REFUSED);
        }
    };
    match nearest::measure(candidates).await {
        Ok(relay) => {
            println!("{relay}");
            std::process::ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("albedo-iroh: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}
