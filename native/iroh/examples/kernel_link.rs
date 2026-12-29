//! Manual loopback check. Run `id` once for each private state directory.
//! Give each process the other endpoint's public ID, never its key.

#[cfg(not(unix))]
fn main() {}

#[cfg(unix)]
fn main() -> albedo_iroh::Result<()> {
    local::run()
}

#[cfg(unix)]
mod local {
    use std::{
        env, fs,
        net::{Ipv4Addr, SocketAddrV4},
        path::Path,
    };

    use albedo_iroh::{
        Result,
        mesh::kernel_link,
        transport::{self, Identity},
    };
    use iroh::EndpointAddr;
    use tokio::{
        net::UnixListener,
        signal::unix::{SignalKind, signal},
    };

    const USAGE: &str = "usage: kernel_link id STATE_DIR
       kernel_link host STATE_DIR VISITOR_ID HOST.sock
       kernel_link visit STATE_DIR HOST_ID 127.0.0.1:PORT VISIT.sock";

    #[tokio::main(flavor = "current_thread")]
    pub async fn run() -> Result<()> {
        let args: Vec<_> = env::args_os().skip(1).collect();
        let [mode, state, rest @ ..] = args.as_slice() else {
            return Err(USAGE.into());
        };
        let mode = mode.to_str().ok_or(USAGE)?;
        let identity = Identity::open(Path::new(state)).await?;
        if mode == "id" && rest.is_empty() {
            println!("{}", identity.id());
            return Ok(());
        }

        let mut terminate = signal(SignalKind::terminate())?;
        let builder = transport::loopback(0)?;
        let builder = if mode == "host" {
            transport::listener(builder, &[kernel_link::ALPN])
        } else {
            builder
        };
        let endpoint = identity.bind_with(builder).await?;
        let stop = async {
            tokio::select! {
                _ = terminate.recv() => (),
                _ = tokio::signal::ctrl_c() => (),
            }
        };
        let result = match (mode, rest) {
            ("host", [visitor, path]) => {
                let visitor = visitor.to_str().ok_or(USAGE)?.parse()?;
                let addr = endpoint.addr();
                let local = addr.ip_addrs().next().ok_or("no loopback address")?;
                println!("READY {local}");
                tokio::select! {
                    result = kernel_link::host(&endpoint, visitor, Path::new(path)) => result,
                    () = stop => Ok(()),
                }
            }
            ("visit", [host, addr, path]) => {
                let host = host.to_str().ok_or(USAGE)?.parse()?;
                let addr: SocketAddrV4 = addr.to_str().ok_or(USAGE)?.parse()?;
                if *addr.ip() != Ipv4Addr::LOCALHOST {
                    return Err(USAGE.into());
                }
                let peer = EndpointAddr::new(host).with_ip_addr(addr.into());
                let visitor = kernel_link::Visitor::connect(&endpoint, peer).await?;
                let listener = UnixListener::bind(path)?;
                println!("READY");
                let result = tokio::select! {
                    result = visitor.visit(listener) => result,
                    () = stop => Ok(()),
                };
                fs::remove_file(path)?;
                result
            }
            _ => Err(USAGE.into()),
        };
        endpoint.close().await;
        result
    }
}
