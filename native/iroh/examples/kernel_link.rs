//! Manual kernel transport check. Both socket paths belong in a private scratch directory.
//! Each visitor gets a stream on one authenticated loopback connection.

#[cfg(not(unix))]
fn main() {}

#[cfg(unix)]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    local::run()
}

#[cfg(unix)]
mod local {
    use std::{env, error::Error, net::Ipv4Addr, path::Path};

    use albedo_iroh::transport;
    use futures_util::{StreamExt, stream::FuturesUnordered};
    use iroh::{
        Endpoint, RelayMode,
        endpoint::{Builder, Connection, RecvStream, SendStream, VarInt, presets},
    };
    use tokio::{
        io::{copy_bidirectional, join},
        net::{UnixListener, UnixStream},
        signal::unix::{SignalKind, signal},
    };

    const ALPN: &[u8] = b"albedo/kernel-link-test/1";
    const LIMIT: usize = 16;
    type Result<T> = std::result::Result<T, Box<dyn Error>>;

    fn loopback() -> Result<Builder> {
        Ok(Endpoint::builder(presets::Minimal)
            .relay_mode(RelayMode::Disabled)
            .clear_ip_transports()
            .bind_addr((Ipv4Addr::LOCALHOST, 0))?)
    }

    #[tokio::main(flavor = "current_thread")]
    pub async fn run() -> Result<()> {
        let args: Vec<_> = env::args_os().collect();
        let [_, visit, host] = args.as_slice() else {
            return Err("usage: kernel_link VISIT.sock HOST.sock".into());
        };
        let server = transport::listener(loopback()?, ALPN).bind().await?;
        let client = loopback()?.bind().await?;
        let accept = async {
            let attempt = server.accept().await.ok_or("listener closed")?;
            Result::Ok(attempt.await?)
        };
        let connect = async { Result::Ok(client.connect(server.addr(), ALPN).await?) };
        let (dial, incoming) = tokio::try_join!(connect, accept)?;
        if incoming.remote_id() != client.id() {
            return Err("unexpected client".into());
        }
        incoming.set_max_concurrent_bi_streams(VarInt::from_u32(LIMIT.try_into()?));
        let mut terminate = signal(SignalKind::terminate())?;
        let sockets = UnixListener::bind(visit)?;
        println!("READY");
        let result = tokio::select! {
            result = serve(sockets, Path::new(host), dial, incoming) => result,
            _ = terminate.recv() => Ok(()),
            _ = tokio::signal::ctrl_c() => Ok(()),
        };
        std::fs::remove_file(visit)?;
        result
    }

    async fn serve(
        listener: UnixListener,
        host: &Path,
        dial: Connection,
        incoming: Connection,
    ) -> Result<()> {
        let mut visits = FuturesUnordered::new();
        let mut hosts = FuturesUnordered::new();
        loop {
            tokio::select! {
                socket = listener.accept(), if visits.len() < LIMIT => {
                    visits.push(visit(socket?.0, &dial));
                }
                stream = incoming.accept_bi(), if hosts.len() < LIMIT => {
                    hosts.push(forward(host, stream?));
                }
                Some(result) = visits.next() => report("visitor", result),
                Some(result) = hosts.next() => report("host", result),
                error = dial.closed() => return Err(error.into()),
            }
        }
    }

    fn report(side: &str, result: Result<()>) {
        if let Err(error) = result {
            eprintln!("{side}: {error}");
        }
    }

    async fn visit(mut socket: UnixStream, connection: &Connection) -> Result<()> {
        let (mut send, recv) = connection.open_bi().await?;
        // QUIC announces a stream on its first write. The host may speak first.
        send.write_all(&[0]).await?;
        copy_bidirectional(&mut socket, &mut join(recv, send)).await?;
        Ok(())
    }

    async fn forward(host: &Path, (send, mut recv): (SendStream, RecvStream)) -> Result<()> {
        recv.read_exact(&mut [0]).await?;
        let mut socket = UnixStream::connect(host).await?;
        copy_bidirectional(&mut socket, &mut join(recv, send)).await?;
        Ok(())
    }
}
