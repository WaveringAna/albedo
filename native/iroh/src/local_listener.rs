//! A browser on this machine can send iroh datagrams without a relay. The
//! companion still admits each QUIC connection and checks its pairing grant.
use std::{future::pending, io::Cursor, sync::Arc, time::Duration};

use albedo_iroh::Result;
use futures_util::{SinkExt, StreamExt};
use http::{HeaderMap, HeaderName, HeaderValue, header};
use tokio::{
    io::{self, AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, BufReader},
    net::{TcpListener, TcpStream},
    task::JoinSet,
    time::{self, Instant, timeout},
};
use tokio_websockets::{Limits, Message, ServerBuilder, WebSocketStream};

use super::loopback::{Hub, Link, MAX_PACKET};

const HOST: &str = "127.0.0.1:4319";
const ORIGIN: &str = "https://app.albedo.sh";
const MAX_HANDSHAKE: u64 = 8192;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(3);
const SEND_TIMEOUT: Duration = Duration::from_secs(5);
const IDLE_TIMEOUT: Duration = Duration::from_secs(60);

pub(super) struct Listener {
    socket: Option<TcpListener>,
    hub: Arc<Hub>,
    peers: JoinSet<Result<()>>,
}

impl Listener {
    pub async fn bind(hub: Arc<Hub>) -> Self {
        Self {
            // A busy port leaves the relay available as usual.
            socket: TcpListener::bind(HOST).await.ok(),
            hub,
            peers: JoinSet::new(),
        }
    }

    pub async fn accept(&mut self) {
        let Some(listener) = &self.socket else {
            return pending().await;
        };
        let Ok((socket, _)) = listener.accept().await else {
            // Avoid spinning on persistent errors such as descriptor exhaustion.
            time::sleep(Duration::from_millis(100)).await;
            return;
        };
        while self.peers.try_join_next().is_some() {}
        if self.peers.len() < super::MAX_CONNECTIONS {
            self.peers.spawn(serve(socket, self.hub.clone()));
        }
    }

    pub async fn switch(&mut self, hub: Arc<Hub>) {
        self.peers.shutdown().await;
        self.hub = hub;
    }

    pub fn retire(&mut self) {
        // An existing peer may still be waiting for the answer being drained.
        self.socket = None;
    }
}

async fn serve(socket: TcpStream, hub: Arc<Hub>) -> Result<()> {
    socket.set_nodelay(true)?;
    let ws = timeout(HANDSHAKE_TIMEOUT, upgrade(socket)).await??;
    bridge(ws, hub.attach()).await
}

async fn bridge(
    mut ws: WebSocketStream<impl AsyncRead + AsyncWrite + Unpin>,
    link: Link,
) -> Result<()> {
    let idle = time::sleep(IDLE_TIMEOUT);
    tokio::pin!(idle);
    loop {
        tokio::select! {
            () = &mut idle => return Ok(()),
            message = ws.next() => {
                let Some(message) = message else { return Ok(()) };
                let message = message?;
                if !message.is_binary() {
                    if message.is_text() {
                        return Ok(());
                    }
                    // Flush automatic control replies without extending the idle deadline.
                    timeout(SEND_TIMEOUT, ws.flush()).await??;
                    continue;
                }
                if message.as_payload().is_empty() {
                    return Ok(());
                }
                link.receive(message.as_payload());
            }
            packet = link.next() => {
                let Some(packet) = packet else { return Ok(()) };
                timeout(SEND_TIMEOUT, ws.send(Message::binary(packet))).await??;
            }
        }
        idle.as_mut().reset(Instant::now() + IDLE_TIMEOUT);
    }
}

async fn upgrade(
    socket: TcpStream,
) -> Result<WebSocketStream<impl AsyncRead + AsyncWrite + Unpin>> {
    // ServerBuilder::accept sends 101 before returning and merges duplicate
    // headers. Check the original request first, then replay it to the codec.
    let (read, write) = socket.into_split();
    let mut reader = BufReader::new(read).take(MAX_HANDSHAKE);
    let mut head = String::new();
    while !head.ends_with("\r\n\r\n") {
        if reader.read_line(&mut head).await? == 0 {
            return Err("incomplete or oversized WebSocket handshake".into());
        }
    }
    check_request(&head)?;
    let input = Cursor::new(head.into_bytes()).chain(reader.into_inner());
    let (_, ws) = ServerBuilder::new()
        .limits(Limits::default().max_payload_len(Some(MAX_PACKET)))
        .accept(io::join(input, write))
        .await?;
    Ok(ws)
}

fn check_request(head: &str) -> Result<()> {
    let mut lines = head.trim_end_matches("\r\n").split("\r\n");
    if lines.next() != Some("GET /iroh HTTP/1.1") {
        return Err("invalid loopback request".into());
    }
    let mut headers = HeaderMap::new();
    for line in lines {
        let (name, value) = line.split_once(':').ok_or("invalid loopback header")?;
        headers.append(
            HeaderName::from_bytes(name.as_bytes())?,
            HeaderValue::from_str(value.trim_matches([' ', '\t']))?,
        );
    }
    if !headers.get_all(header::HOST).iter().eq([HOST])
        || !headers.get_all(header::ORIGIN).iter().eq([ORIGIN])
        || headers.contains_key(header::TRANSFER_ENCODING)
        || headers.contains_key(header::CONTENT_LENGTH)
    {
        return Err("invalid loopback headers".into());
    }
    Ok(())
}

#[cfg(test)]
mod transport_test {
    use albedo_iroh::ALPN;
    use iroh::{Endpoint, EndpointAddr, TransportAddr, endpoint::presets};
    use proptest::prelude::*;
    use tokio_websockets::{ClientBuilder, Config};

    use super::*;

    fn values(
        expected: &'static str,
        other: &'static str,
    ) -> impl Strategy<Value = Vec<&'static str>> {
        prop_oneof![
            Just(vec![expected]),
            prop::collection::vec(prop_oneof![Just(expected), Just(other)], 0..3),
        ]
    }

    proptest! {
        #![proptest_config(crate::property::config(256))]

        #[test]
        fn upgrade_requires_exactly_one_host_and_origin(
            hosts in values(HOST, "localhost:4319"),
            origins in values(ORIGIN, "https://app.albedo.sh.example"),
            method in prop_oneof![3 => Just("GET"), 1 => Just("POST")],
            path in prop_oneof![4 => Just("/iroh"), 1 => Just("/iroh/"), 1 => Just("/iroh?x")],
        ) {
            let mut request = format!("{method} {path} HTTP/1.1\r\n");
            for host in &hosts {
                request.push_str(&format!("hoSt: {host}\r\n"));
            }
            for origin in &origins {
                request.push_str(&format!("ORIGIN: {origin}\r\n"));
            }
            request.push_str("\r\n");
            let allowed = hosts == [HOST] && origins == [ORIGIN]
                && method == "GET" && path == "/iroh";
            prop_assert_eq!(check_request(&request).is_ok(), allowed);
        }
    }

    async fn browser(
        local: &mut Listener,
        origin: &'static str,
    ) -> Result<WebSocketStream<TcpStream>> {
        let socket = TcpStream::connect(local.socket.as_ref().unwrap().local_addr()?).await?;
        local.accept().await;
        let (ws, _) = ClientBuilder::new()
            .uri("ws://127.0.0.1:4319/iroh")?
            .add_header(header::ORIGIN, HeaderValue::from_static(origin))?
            .config(Config::default().frame_size(MAX_PACKET / 2))
            .connect_on(socket)
            .await?;
        Ok(ws)
    }

    async fn endpoint(hub: Arc<Hub>) -> Result<Endpoint> {
        Ok(Endpoint::builder(presets::Minimal)
            .clear_ip_transports()
            .clear_relay_transports()
            .add_custom_transport(hub)
            .alpns(vec![ALPN.to_vec()])
            .bind()
            .await?)
    }

    async fn listener() -> Result<Listener> {
        Ok(Listener {
            socket: Some(TcpListener::bind("127.0.0.1:0").await?),
            hub: Hub::new(),
            peers: JoinSet::new(),
        })
    }

    async fn assert_closed(mut ws: WebSocketStream<TcpStream>) -> Result<()> {
        if let Some(Ok(message)) = timeout(HANDSHAKE_TIMEOUT, ws.next()).await? {
            assert!(message.is_close());
        }
        Ok(())
    }

    #[tokio::test]
    async fn a_foreign_origin_never_receives_an_upgrade() -> Result<()> {
        let mut local = listener().await?;
        assert!(browser(&mut local, "https://example.org").await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn fragmented_datagram_over_the_limit_closes_the_socket() -> Result<()> {
        let mut local = listener().await?;
        let mut ws = browser(&mut local, ORIGIN).await?;
        ws.send(Message::binary(vec![0; MAX_PACKET + 1])).await?;
        assert_closed(ws).await
    }

    #[tokio::test]
    async fn switch_disconnects_old_peers_and_carries_quic_to_the_new_endpoint() -> Result<()> {
        let mut local = listener().await?;
        let old = browser(&mut local, "https://app.albedo.sh").await?;
        let hub = Hub::new();
        let server = endpoint(hub.clone()).await?;
        local.switch(hub).await;
        assert_closed(old).await?;

        let ws = browser(&mut local, ORIGIN).await?;
        let link = Hub::new().attach();
        let client = endpoint(link.hub.clone()).await?;
        let peer =
            EndpointAddr::new(server.id()).with_addrs([TransportAddr::Custom(link.addr.clone())]);
        let exchange = async {
            let accept = async { server.accept().await.unwrap().await };
            let (outgoing, incoming) = tokio::join!(client.connect(peer, ALPN), accept);
            let (outgoing, incoming) = (outgoing?, incoming?);
            let (mut send, _recv) = outgoing.open_bi().await?;
            send.write_all(b"hello").await?;
            send.finish()?;
            let (_send, mut recv) = incoming.accept_bi().await?;
            assert_eq!(recv.read_to_end(5).await?, b"hello");
            Ok(())
        };
        tokio::select! {
            _ = bridge(ws, link) => panic!("WebSocket closed before delivery"),
            result = timeout(Duration::from_secs(5), exchange) => result?,
        }
    }
}
