//! Multiplex Unix sockets over one authenticated connection. The local socket
//! owner admits each mesh stream by peer ID, before it reads any request bytes.

use std::{path::Path, time::Duration};

use futures_util::{StreamExt, stream::FuturesUnordered};
use iroh::endpoint::{Connection, RecvStream, SendStream, VarInt};
use tokio::{
    io::{AsyncWriteExt, Join, copy, join},
    net::UnixStream,
    sync::Semaphore,
    time::{sleep, timeout},
};

use crate::Result;

pub(crate) const STREAMS: usize = 16;
pub(crate) const ADMISSION: Duration = Duration::from_secs(5);
pub(crate) const IDLE: Duration = Duration::from_secs(45);

pub(crate) type Stream = Join<RecvStream, SendStream>;

pub(crate) async fn open(connection: &Connection) -> Result<Stream> {
    let (mut send, recv) = connection.open_bi().await?;
    // QUIC announces a stream on its first write. The host may speak first.
    send.write_all(&[0]).await?;
    Ok(join(recv, send))
}

pub(crate) async fn serve(
    connection: &Connection,
    socket: &Path,
    preface: &[u8],
    budget: &Semaphore,
    idle: impl Fn() -> bool,
) -> Result<()> {
    connection.set_max_concurrent_bi_streams(VarInt::from_u32(STREAMS.try_into()?));
    let mut streams = FuturesUnordered::new();
    loop {
        tokio::select! {
            stream = connection.accept_bi(), if streams.len() < STREAMS => {
                let stream = stream?;
                if let Ok(permit) = budget.try_acquire() {
                    streams.push(async move {
                        let _permit = permit;
                        forward(socket, stream, preface).await
                    });
                }
            }
            Some(result) = streams.next() => report(result),
            _ = connection.closed() => return Ok(()),
            () = sleep(IDLE), if streams.is_empty() => {
                if idle() {
                    connection.close(0u32.into(), b"idle");
                    return Ok(());
                }
            }
        }
    }
}

async fn forward(
    host: &Path,
    (mut send, mut recv): (SendStream, RecvStream),
    preface: &[u8],
) -> Result<()> {
    let mut socket = timeout(ADMISSION, async {
        let mut start = [0];
        recv.read_exact(&mut start).await?;
        if start != [0] {
            return Err("invalid socket stream".into());
        }
        let mut socket = UnixStream::connect(host).await?;
        if !preface.is_empty() {
            socket.write_all(preface).await?;
            send.write_all(&[0]).await?;
        }
        Result::Ok(socket)
    })
    .await??;
    let (mut read, mut write) = socket.split();
    let request = async {
        copy(&mut recv, &mut write).await?;
        write.shutdown().await
    };
    let response = async {
        copy(&mut read, &mut send).await?;
        send.shutdown().await
    };
    tokio::pin!(request, response);
    tokio::select! {
        done = &mut request => {
            done?;
            response.await?;
        }
        done = &mut response => {
            done?;
            // A refused peer cannot pin a socket by withholding its FIN.
            timeout(IDLE, request).await??;
        }
    }
    Ok(())
}

pub(crate) fn report(result: Result<()>) {
    if let Err(error) = result {
        eprintln!("iroh socket link: {error}");
    }
}
