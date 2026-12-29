//! The mesh sidecar owns one endpoint. Its supervisor owns membership and
//! authorizes every incoming stream, including streams on reused connections.

use std::{
    ffi::OsString,
    fs,
    io::{self, Write},
    net::{Ipv4Addr, SocketAddrV4},
    os::unix::fs::{FileTypeExt, PermissionsExt},
    path::Path,
    time::Duration,
};

use iroh::{Endpoint, EndpointAddr, EndpointId, RelayUrl};
use serde::{Deserialize, Serialize};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, BufReader},
    net::{UnixListener, UnixStream},
    signal::unix::{SignalKind, signal},
    sync::oneshot,
    time::timeout,
};

use crate::{
    Result, parse_relay,
    transport::{self, Identity},
};

pub mod kernel_link;
mod pool;
#[cfg(test)]
mod transport_test;

const ALPN: &[u8] = b"albedo/mesh/1";
const USAGE: &str =
    "usage: albedo-iroh mesh --state-dir <absolute path> --relay <HTTPS origin|local>";
const MAX_LINE: u64 = 64 * 1024;

/// Run until the supervisor closes its input pipe or sends a stop signal.
///
/// # Errors
/// Returns a startup or listener error. Per-stream failures leave the endpoint up.
pub async fn run(args: &[OsString]) -> Result<()> {
    let [state, path, flag, value] = args else {
        return Err(USAGE.into());
    };
    let dir = Path::new(path);
    if !dir.is_absolute() {
        return Err("--state-dir must be an absolute path".into());
    }
    if state != "--state-dir" || flag != "--relay" {
        return Err(USAGE.into());
    }
    let relay = match value.to_str().ok_or(USAGE)? {
        "local" => None,
        origin => Some(parse_relay(origin)?),
    };
    let mut terminate = signal(SignalKind::terminate())?;
    let (done, eof) = oneshot::channel();
    std::thread::spawn(move || {
        let _ = io::copy(&mut io::stdin().lock(), &mut io::sink());
        let _ = done.send(());
    });
    let identity = Identity::open(dir).await?;
    let endpoint = bind(&identity, dir, relay.as_ref()).await?;
    let result = tokio::select! {
        _ = eof => Ok(()),
        _ = terminate.recv() => Ok(()),
        _ = tokio::signal::ctrl_c() => Ok(()),
        result = serve(&endpoint, dir, relay) => result,
    };
    endpoint.close().await;
    result
}

async fn bind(identity: &Identity, dir: &Path, relay: Option<&RelayUrl>) -> Result<Endpoint> {
    if let Some(relay) = relay {
        return identity.bind(relay, ALPN).await;
    }

    // In local mode the port is the only route stored by another machine.
    let file = dir.join("loopback.port");
    if let Ok(value) = fs::read_to_string(&file)
        && let Ok(port) = value.parse::<u16>()
        && port != 0
    {
        let builder = transport::listener(transport::loopback(port)?, &[ALPN]);
        if let Ok(endpoint) = identity.bind_with(builder).await {
            return Ok(endpoint);
        }
    }
    let builder = transport::listener(transport::loopback(0)?, &[ALPN]);
    let endpoint = identity.bind_with(builder).await?;
    let pending = dir.join("loopback.port.tmp");
    let _ = fs::remove_file(&pending);
    fs::File::create_new(&pending)?
        .write_all(local_addr(&endpoint)?.port().to_string().as_bytes())?;
    fs::rename(pending, file)?;
    Ok(endpoint)
}

fn local_addr(endpoint: &Endpoint) -> Result<SocketAddrV4> {
    match endpoint.addr().ip_addrs().next() {
        Some(std::net::SocketAddr::V4(addr)) if *addr.ip() == Ipv4Addr::LOCALHOST => Ok(*addr),
        _ => Err("no loopback address".into()),
    }
}

async fn serve(endpoint: &Endpoint, dir: &Path, relay: Option<RelayUrl>) -> Result<()> {
    let route = Destination::local_or_relay(endpoint, relay).await?;
    let socket = dir.join("dial.sock");
    // Only the identity lock holder can replace a previous listener.
    if let Ok(meta) = socket.symlink_metadata()
        && meta.file_type().is_socket()
    {
        fs::remove_file(&socket)?;
    }
    let listener = UnixListener::bind(&socket)?;
    fs::set_permissions(&socket, fs::Permissions::from_mode(0o600))?;
    {
        let mut out = io::stdout().lock();
        serde_json::to_writer(&mut out, &route)?;
        writeln!(out)?;
        out.flush()?;
    }
    pool::serve(
        endpoint,
        &dir.join("incoming.sock"),
        listener,
        route.addr.is_some(),
    )
    .await
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Destination {
    id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    addr: Option<SocketAddrV4>,
    #[serde(skip_serializing_if = "Option::is_none")]
    relay: Option<String>,
}

impl Destination {
    async fn local_or_relay(endpoint: &Endpoint, relay: Option<RelayUrl>) -> Result<Self> {
        let id = endpoint.id().to_string();
        if let Some(relay) = relay {
            timeout(Duration::from_secs(15), endpoint.online())
                .await
                .map_err(|_| "mesh relay did not become ready")?;
            return Ok(Self {
                id,
                addr: None,
                relay: Some(relay.to_string()),
            });
        }
        Ok(Self {
            id,
            addr: Some(local_addr(endpoint)?),
            relay: None,
        })
    }

    async fn read(socket: &mut BufReader<UnixStream>, local: bool) -> Result<EndpointAddr> {
        let mut line = Vec::new();
        socket.take(MAX_LINE).read_until(b'\n', &mut line).await?;
        if line.last() != Some(&b'\n') {
            return Err("invalid mesh dial request".into());
        }
        let request: Self = serde_json::from_slice(&line)?;
        let key: EndpointId = request.id.parse()?;
        if request.id != key.to_string() {
            return Err("invalid mesh endpoint ID".into());
        }
        let peer = EndpointAddr::new(key);
        match (local, request.addr, request.relay) {
            (true, Some(addr), None) if *addr.ip() == Ipv4Addr::LOCALHOST && addr.port() != 0 => {
                Ok(peer.with_ip_addr(addr.into()))
            }
            (false, None, Some(origin)) => Ok(peer.with_relay_url(parse_relay(&origin)?)),
            _ => Err("invalid mesh route".into()),
        }
    }
}
