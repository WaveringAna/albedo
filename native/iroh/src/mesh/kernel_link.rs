//! One kernel link between two configured endpoint IDs. Each local socket
//! gets a bidirectional stream. Dropping either serving future drops its streams.

use std::path::Path;

use futures_util::{StreamExt, stream::FuturesUnordered};
use iroh::{
    Endpoint, EndpointAddr, EndpointId,
    endpoint::{Connection, Incoming},
};
use tokio::{
    io::copy_bidirectional,
    net::{UnixListener, UnixStream},
    sync::Semaphore,
    time::timeout,
};

use crate::{
    Result,
    transport::link::{self, ADMISSION, STREAMS, report},
};

pub const ALPN: &[u8] = b"albedo/kernel-link-test/2";
const ACCEPTED: &[u8] = b"ok";

/// Serve only `visitor` on a dedicated kernel endpoint. Refuse competing
/// connections until the current handshake or link ends.
///
/// # Errors
/// Returns an error if the endpoint stops accepting connections.
pub async fn host(endpoint: &Endpoint, visitor: EndpointId, socket: &Path) -> Result<()> {
    let mut active = FuturesUnordered::new();
    loop {
        tokio::select! {
            incoming = endpoint.accept() => {
                let incoming = incoming.ok_or("kernel endpoint closed")?;
                if active.is_empty() {
                    active.push(serve(incoming, visitor, socket));
                } else {
                    incoming.refuse();
                }
            }
            Some(result) = active.next() => report(result),
        }
    }
}

async fn serve(incoming: Incoming, visitor: EndpointId, socket: &Path) -> Result<()> {
    let connection = timeout(ADMISSION, incoming).await??;
    if connection.remote_id() != visitor || connection.alpn() != ALPN {
        connection.close(1u32.into(), b"kernel access denied");
        return Ok(());
    }
    let mut ack = connection.open_uni().await?;
    ack.write_all(ACCEPTED).await?;
    ack.finish()?;

    link::serve(&connection, socket, &[], &Semaphore::new(STREAMS), || false).await
}

/// A connection the host has admitted for kernel visits.
pub struct Visitor(Connection);

impl Visitor {
    /// Authenticate the host by endpoint ID and wait for admission before
    /// publishing a local socket. The TLS handshake alone does not grant access.
    ///
    /// # Errors
    /// Returns an error on timeout, connection failure or refusal.
    pub async fn connect(endpoint: &Endpoint, host: EndpointAddr) -> Result<Self> {
        timeout(ADMISSION, async {
            let connection = endpoint.connect(host, ALPN).await?;
            let mut ack = connection.accept_uni().await?;
            if ack.read_to_end(ACCEPTED.len()).await? != ACCEPTED {
                return Err("kernel access denied".into());
            }
            Ok(Self(connection))
        })
        .await?
    }

    /// Forward local connections from a listener in a private directory.
    ///
    /// # Errors
    /// Returns an error if the listener fails or the host disconnects.
    pub async fn visit(self, listener: UnixListener) -> Result<()> {
        let mut streams = FuturesUnordered::new();
        loop {
            tokio::select! {
                socket = listener.accept(), if streams.len() < STREAMS => {
                    streams.push(self.open(socket?.0));
                }
                Some(result) = streams.next() => report(result),
                error = self.0.closed() => return Err(error.into()),
            }
        }
    }

    async fn open(&self, mut socket: UnixStream) -> Result<()> {
        let mut stream = link::open(&self.0).await?;
        copy_bidirectional(&mut socket, &mut stream).await?;
        Ok(())
    }
}
