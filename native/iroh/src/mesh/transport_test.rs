use std::{env, path::PathBuf};

use iroh::{SecretKey, endpoint::Connection};
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;

use super::*;
use crate::transport::link;

struct Scratch(PathBuf);

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

async fn request(
    path: &Path,
    address: &Destination,
    payload: &str,
) -> Result<BufReader<UnixStream>> {
    let mut socket = UnixStream::connect(path).await?;
    let request = format!("{}\n{payload}", serde_json::to_string(address)?);
    socket.write_all(request.as_bytes()).await?;
    socket.shutdown().await?;
    Ok(BufReader::new(socket))
}

async fn header(socket: &mut BufReader<UnixStream>) -> Result<Value> {
    let mut line = String::new();
    socket.read_line(&mut line).await?;
    Ok(serde_json::from_str(&line)?)
}

async fn reply(connection: &Connection) -> Result<()> {
    let (mut send, mut recv) = connection.accept_bi().await?;
    let mut marker = [1];
    recv.read_exact(&mut marker).await?;
    assert_eq!(marker, [0]);
    send.write_all(&[0]).await?;
    let data = recv.read_to_end(64).await?;
    send.write_all(&data).await?;
    send.finish()?;
    Ok(())
}

async fn check(mut socket: BufReader<UnixStream>, expected: &str) -> Result<()> {
    assert_eq!(header(&mut socket).await?, json!({"ok":true}));
    let mut answer = String::new();
    socket.read_to_string(&mut answer).await?;
    assert_eq!(answer, expected);
    Ok(())
}

async fn exercise(remote: &Endpoint, dial: &Path, incoming: UnixListener) -> Result<()> {
    let mut destination = Destination::local_or_relay(remote, None).await?;
    let addr = destination.addr.replace("192.0.2.1:1".parse()?);
    let mut refused = request(dial, &destination, "").await?;
    assert_eq!(header(&mut refused).await?["ok"], false);
    destination.addr = addr;

    // One accept must suffice for both cold requests, including the payload
    // received in the same local read as the destination line.
    let first = request(dial, &destination, "a").await?;
    let second = request(dial, &destination, "b").await?;
    let link = remote.accept().await.unwrap().await?;
    reply(&link).await?;
    reply(&link).await?;
    check(first, "a").await?;
    check(second, "b").await?;

    let mut reverse = link::open(&link).await?;
    let mut socket = BufReader::new(incoming.accept().await?.0);
    assert_eq!(
        header(&mut socket).await?,
        json!({"id":remote.id().to_string()})
    );
    assert_eq!(reverse.read_u8().await?, 0);
    link.close(0u32.into(), b"restart");
    assert_eq!(socket.read(&mut [0]).await?, 0);

    let third = request(dial, &destination, "after close").await?;
    let replacement = remote.accept().await.unwrap().await?;
    reply(&replacement).await?;
    check(third, "after close").await
}

async fn initial_run(dir: &Path) -> Result<SocketAddrV4> {
    let identity = Identity::open(dir).await?;
    let local = bind(&identity, dir, None).await?;
    let address = local_addr(&local)?;
    let remote = transport::listener(transport::loopback(0)?, &[ALPN])
        .bind()
        .await?;
    let dial = dir.join("dial.sock");
    let incoming = dir.join("incoming.sock");
    let server = pool::serve(&local, &incoming, UnixListener::bind(&dial)?, true);
    let checks = exercise(&remote, &dial, UnixListener::bind(&incoming)?);
    tokio::select! {
        result = server => panic!("mesh stopped early: {result:?}"),
        result = timeout(Duration::from_secs(10), checks) => result??,
    }
    tokio::join!(local.close(), remote.close());
    Ok(address)
}

#[test]
fn streams_share_a_link_until_disconnect() -> Result<()> {
    let name = SecretKey::generate().public().to_string();
    let dir = Scratch(env::temp_dir().join(&name[..16]));
    // As on a process restart, drop all tasks holding the old UDP socket
    // before reopening the saved identity and port.
    let runtime = || {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
    };
    let address = runtime()?.block_on(initial_run(&dir.0))?;
    runtime()?.block_on(async {
        let identity = Identity::open(&dir.0).await?;
        let restarted = bind(&identity, &dir.0, None).await?;
        assert_eq!(address, local_addr(&restarted)?);
        restarted.close().await;
        Ok(())
    })
}
