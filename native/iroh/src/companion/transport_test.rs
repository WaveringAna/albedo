//! The companion's serving loop over a real local iroh connection, with a
//! stand-in daemon on loopback. These tests see what the pure tests in
//! `companion.rs` cannot: how streams queue, finish, and close on the wire.

use std::{
    collections::HashMap,
    fmt::Write as _,
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
    time::Duration,
};

use albedo_iroh::{
    ALPN, ALPN_ZSTD, CHUNK_SIZE, Grant, Hello, HttpRequest, Purpose, Request, Response, Result,
    SignIn, parse_relay, proof_message, protocol_refused, read_json, transport, write_json,
};
use iroh::{
    Endpoint, RelayMode, SecretKey,
    endpoint::{Connection, QuicTransportConfig, VarInt, presets},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::TcpListener,
    sync::{Notify, Semaphore, mpsc, watch},
    time,
};

use super::{
    Daemon, DeliveryDeadline, MAX_LONG_STREAMS_PER_CONNECTION, MAX_STREAMS_PER_CONNECTION, Shared,
    Slots,
};
use crate::desktop::coding;

async fn listener() -> Endpoint {
    let local = Endpoint::builder(presets::Minimal).relay_mode(RelayMode::Disabled);
    transport::listener(local, super::WEB_ALPNS)
        .bind()
        .await
        .unwrap()
}

pub const SIGNER: &str = "4f3c0a7b9e1d2c5f6a8b0c1d2e3f405162738495a6b7c8d9e0f1a2b3c4d5e6f7";
pub const TOKEN: &str = "test-helper-token";

/// A request the stand-in daemon received.
#[derive(Clone, Debug)]
pub struct Seen {
    pub path: String,
    pub headers: HashMap<String, String>,
    pub body: Vec<u8>,
}

/// The stand-in daemon's answer: status, headers, and body.
pub type Reply = (u16, Vec<(String, String)>, Vec<u8>);

type Handler = Arc<dyn Fn(Seen) -> Pin<Box<dyn Future<Output = Reply> + Send>> + Send + Sync>;

/// A loopback HTTP/1.1 server that answers each request with `handler`,
/// keeping every request it saw.
pub struct FakeDaemon {
    pub port: u16,
    pub seen: Arc<Mutex<Vec<Seen>>>,
    updates: watch::Receiver<usize>,
}

impl FakeDaemon {
    pub async fn start(handler: Handler) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let (notify, updates) = watch::channel(0usize);
        let log = seen.clone();
        tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                let handler = handler.clone();
                let log = log.clone();
                let notify = notify.clone();
                tokio::spawn(async move {
                    let _ = serve_http(socket, handler, log, notify).await;
                });
            }
        });
        Self {
            port,
            seen,
            updates,
        }
    }

    pub fn paths(&self) -> Vec<String> {
        self.seen
            .lock()
            .unwrap()
            .iter()
            .filter(|seen| !seen.path.starts_with("/server/iroh/browsers/"))
            .map(|seen| seen.path.clone())
            .collect()
    }

    /// Waits until `ready` holds for the non-membership paths recorded so far,
    /// or fails after five seconds.
    pub async fn wait_paths(&self, mut ready: impl FnMut(&[String]) -> bool) {
        let mut updates = self.updates.clone();
        time::timeout(Duration::from_secs(5), async {
            loop {
                // Observe the current generation before reading `seen`, so any
                // request recorded afterwards still wakes `changed()`.
                updates.borrow_and_update();
                let paths = self.paths();
                if ready(&paths) {
                    return;
                }
                updates.changed().await.unwrap();
            }
        })
        .await
        .expect("the condition did not hold in time");
    }
}

async fn serve_http(
    socket: tokio::net::TcpStream,
    handler: Handler,
    log: Arc<Mutex<Vec<Seen>>>,
    notify: watch::Sender<usize>,
) -> Result<()> {
    let (read, mut write) = socket.into_split();
    let mut read = BufReader::new(read);
    loop {
        let mut line = String::new();
        if read.read_line(&mut line).await? == 0 {
            return Ok(());
        }
        let mut parts = line.split_whitespace().skip(1);
        let path = parts.next().unwrap_or_default().to_owned();
        let mut headers = HashMap::new();
        loop {
            let mut header = String::new();
            read.read_line(&mut header).await?;
            let header = header.trim_end();
            if header.is_empty() {
                break;
            }
            if let Some((name, value)) = header.split_once(':') {
                headers.insert(name.trim().to_ascii_lowercase(), value.trim().to_owned());
            }
        }
        let length = headers
            .get("content-length")
            .and_then(|value| value.parse().ok())
            .unwrap_or(0);
        let mut body = vec![0; length];
        read.read_exact(&mut body).await?;
        let seen = Seen {
            path,
            headers,
            body,
        };
        log.lock().unwrap().push(seen.clone());
        notify.send_modify(|count| *count += 1);
        let (status, headers, body) = handler(seen).await;
        let mut head = format!("HTTP/1.1 {status} X\r\n");
        for (name, value) in headers {
            write!(head, "{name}: {value}\r\n").unwrap();
        }
        if status != 204 && status != 101 {
            write!(head, "content-length: {}\r\n", body.len()).unwrap();
        }
        head.push_str("\r\n");
        write.write_all(head.as_bytes()).await?;
        write.write_all(&body).await?;
        if status == 101 {
            // An accepted socket stays open, silent, until the test ends.
            std::future::pending::<()>().await;
        }
    }
}

/// The headers that accept a WebSocket upgrade carrying `key`.
pub fn upgrade(key: &str) -> Vec<(String, String)> {
    use base64::Engine as _;
    let digest = sha1(format!("{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11").as_bytes());
    vec![
        ("upgrade".into(), "websocket".into()),
        ("connection".into(), "Upgrade".into()),
        (
            "sec-websocket-accept".into(),
            base64::engine::general_purpose::STANDARD.encode(digest),
        ),
    ]
}

/// SHA-1, which the WebSocket handshake needs and no dependency of the
/// tests exposes.
fn sha1(data: &[u8]) -> [u8; 20] {
    let mut state: [u32; 5] = [
        0x6745_2301,
        0xEFCD_AB89,
        0x98BA_DCFE,
        0x1032_5476,
        0xC3D2_E1F0,
    ];
    let mut message = data.to_vec();
    message.push(0x80);
    while message.len() % 64 != 56 {
        message.push(0);
    }
    message.extend_from_slice(&(data.len() as u64 * 8).to_be_bytes());
    for block in message.as_chunks::<64>().0 {
        let mut words = [0u32; 80];
        for (n, word) in block.as_chunks::<4>().0.iter().enumerate() {
            words[n] = u32::from_be_bytes(*word);
        }
        for n in 16..80 {
            words[n] = (words[n - 3] ^ words[n - 8] ^ words[n - 14] ^ words[n - 16]).rotate_left(1);
        }
        let [mut a, mut b, mut c, mut d, mut e] = state;
        for (n, word) in words.iter().enumerate() {
            let (f, k) = match n {
                0..20 => ((b & c) | (!b & d), 0x5A82_7999),
                20..40 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..60 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let next = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(*word);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = next;
        }
        for (value, add) in state.iter_mut().zip([a, b, c, d, e]) {
            *value = value.wrapping_add(add);
        }
    }
    let mut digest = [0u8; 20];
    for (n, value) in state.iter().enumerate() {
        digest[n * 4..n * 4 + 4].copy_from_slice(&value.to_be_bytes());
    }
    digest
}

/// Answers the companion's membership polls as paired, and everything else
/// with `files`.
pub fn handler<F, Fut>(files: F) -> Handler
where
    F: Fn(Seen) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Reply> + Send + 'static,
{
    let files = Arc::new(files);
    Arc::new(move |seen: Seen| {
        let files = files.clone();
        Box::pin(async move {
            if seen.path.starts_with("/server/iroh/browsers/") {
                (204, vec![], vec![])
            } else {
                files(seen).await
            }
        })
    })
}

/// A companion's serving loop for admitted peers of a stand-in daemon, on a
/// local endpoint. Each browser that connects is served as an admitted peer.
/// Notifying `close` closes the companion's endpoint, as the daemon does when
/// it closes the companion's input, and `retire` is the daemon's retirement
/// signal.
pub struct Companion {
    address: iroh::EndpointAddr,
    browser: QuicTransportConfig,
    pub retire: Arc<watch::Sender<Option<u64>>>,
    pub close: Arc<Notify>,
}

/// Drives a companion's retirement delivery deadline deterministically:
/// `armed` resolves once the companion starts waiting, and `expire` ends the
/// wait on command.
struct DeliveryGate {
    armed: watch::Receiver<bool>,
    expire: watch::Sender<bool>,
}

impl DeliveryGate {
    fn pair() -> (Self, DeliveryDeadline) {
        let (mark_armed, armed) = watch::channel(false);
        let (expire, expired) = watch::channel(false);
        let deadline: DeliveryDeadline = Arc::new(move || {
            mark_armed.send_replace(true);
            let mut expired = expired.clone();
            Box::pin(async move {
                let _ = expired.wait_for(|&done| done).await;
            })
        });
        (Self { armed, expire }, deadline)
    }

    async fn armed(&mut self) {
        let _ = self.armed.wait_for(|&started| started).await;
    }

    fn expire(&self) {
        self.expire.send_replace(true);
    }
}

impl Companion {
    pub async fn start(daemon: &FakeDaemon, browser: QuicTransportConfig) -> Self {
        Self::start_with(daemon, browser, |shared, _| shared).await
    }

    /// `start`, but when `retire_on_answer` is set each stream's exchange
    /// signals the retirement that drains that stream as it ends, in the
    /// poll that ends it.
    pub async fn start_retiring_on_answer(
        daemon: &FakeDaemon,
        browser: QuicTransportConfig,
        retire_on_answer: bool,
    ) -> Self {
        Self::start_with(daemon, browser, move |shared, retire| {
            if retire_on_answer {
                let retire = retire.clone();
                shared.on_answer(Arc::new(move |stream| {
                    retire.send_replace(Some(stream));
                }))
            } else {
                shared
            }
        })
        .await
    }

    /// `start`, returning a signal that triggers when a connection's
    /// short-stream budget fills and waits for a handler to free.
    async fn start_with_budget_signal(
        daemon: &FakeDaemon,
        browser: QuicTransportConfig,
    ) -> (Self, watch::Receiver<bool>) {
        let (notify, full) = watch::channel(false);
        let companion = Self::start_with(daemon, browser, move |shared, _| {
            shared.on_stream_budget_full(notify)
        })
        .await;
        (companion, full)
    }

    /// `start`, returning a gate that observes and triggers the retirement
    /// delivery deadline.
    async fn start_with_delivery_deadline(
        daemon: &FakeDaemon,
        browser: QuicTransportConfig,
    ) -> (Self, DeliveryGate) {
        let (gate, deadline) = DeliveryGate::pair();
        let companion = Self::start_with(daemon, browser, move |shared, _| {
            shared.with_delivery_deadline(deadline)
        })
        .await;
        (companion, gate)
    }

    async fn start_with(
        daemon: &FakeDaemon,
        browser: QuicTransportConfig,
        configure: impl FnOnce(Shared, &Arc<watch::Sender<Option<u64>>>) -> Shared,
    ) -> Self {
        let server = listener().await;
        let address = server.addr();
        let (retire, retiring) = watch::channel(None);
        let retire = Arc::new(retire);
        let shared = Shared::new(Arc::new(Daemon::new(daemon.port, TOKEN).unwrap()), retiring);
        let shared = configure(shared, &retire);
        let close = Arc::new(Notify::new());
        let closing = close.clone();
        tokio::spawn(async move {
            let slots = Slots::new(8, 8);
            loop {
                tokio::select! {
                    incoming = server.accept() => {
                        let Some(incoming) = incoming else { break };
                        let Ok(connection) = incoming.await else { continue };
                        let shared = shared.clone();
                        let mut slot = slots.reserve(SIGNER).unwrap();
                        tokio::spawn(async move {
                            let _ = shared.serve_peer(RELAY, SIGNER, &connection, &mut slot).await;
                            connection.close(0u32.into(), b"");
                        });
                    }
                    () = closing.notified() => break,
                }
            }
            server.close().await;
        });
        Self {
            address,
            browser,
            retire,
            close,
        }
    }

    /// A new browser connection to this companion.
    pub async fn connect(&self) -> Peer {
        self.connect_with(ALPN).await
    }

    async fn connect_with(&self, alpn: &'static [u8]) -> Peer {
        let client = Endpoint::builder(presets::Minimal)
            .relay_mode(RelayMode::Disabled)
            .transport_config(self.browser.clone())
            .bind()
            .await
            .unwrap();
        let connection = client.connect(self.address.clone(), alpn).await.unwrap();
        Peer {
            connection,
            _endpoint: client,
            close: self.close.clone(),
            retire: self.retire.clone(),
        }
    }
}

/// A browser's connection to its own companion, which serves it as an
/// admitted peer of `daemon`.
pub async fn admitted_connection(daemon: &FakeDaemon) -> Peer {
    admitted_connection_with(daemon, QuicTransportConfig::builder().build()).await
}

/// `admitted_connection` with the browser's transport set to `browser`.
pub async fn admitted_connection_with(daemon: &FakeDaemon, browser: QuicTransportConfig) -> Peer {
    Companion::start(daemon, browser).await.connect().await
}

pub struct Peer {
    pub connection: Connection,
    /// Kept so the browser's endpoint stays open.
    pub _endpoint: Endpoint,
    pub close: Arc<Notify>,
    pub retire: Arc<watch::Sender<Option<u64>>>,
}

/// The relay the companion under test reports for its connections.
pub const RELAY: &str = "https://relay.example.org/";

/// Sends one request on its own stream, as the browser binding does, and
/// reads the whole response.
pub async fn exchange(
    connection: Connection,
    method: &str,
    path: &str,
    body: &[u8],
) -> Result<(Response, Vec<u8>)> {
    let (mut send, mut recv) = connection.open_bi().await?;
    let request = Request::Http(HttpRequest {
        method: method.into(),
        path: path.into(),
        headers: vec![],
        body_bytes: body.len(),
    });
    write_json(&mut send, &request).await?;
    let compressed = albedo_iroh::compressed(&connection);
    albedo_iroh::wire::write_body_chunk(&mut send, body, compressed).await?;
    send.finish()?;
    let mut response: Response = read_json(&mut recv).await?;
    let mut reader = coding::Body::new(&mut response.headers, compressed);
    let mut body = Vec::new();
    while let Some(chunk) = reader
        .read(&mut recv)
        .await
        .map_err(|_| "invalid response body")?
    {
        assert!(body.len() + chunk.len() <= 1 << 20);
        body.extend_from_slice(&chunk);
    }
    Ok((response, body))
}

/// Opens a socket and sends its request, leaving the response to the
/// caller. The send side stays open, since finishing it closes the socket.
pub async fn socket(
    connection: Connection,
    path: &str,
) -> Result<(iroh::endpoint::SendStream, iroh::endpoint::RecvStream)> {
    let (mut send, recv) = connection.open_bi().await?;
    let request = Request::Socket { path: path.into() };
    write_json(&mut send, &request).await?;
    Ok((send, recv))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_request_past_the_stream_budget_waits_for_a_free_handler() {
    // Each held file waits for one permit; `/free` answers at once.
    let gate = Arc::new(Semaphore::new(0));
    let release = gate.clone();
    let daemon = FakeDaemon::start(handler(move |seen: Seen| {
        let gate = gate.clone();
        async move {
            if seen.path != "/free" {
                gate.acquire().await.unwrap().forget();
            }
            (200, vec![], seen.path.into_bytes())
        }
    }))
    .await;
    let (companion, mut budget_full) =
        Companion::start_with_budget_signal(&daemon, QuicTransportConfig::builder().build()).await;
    let peer = companion.connect().await;
    let connection = peer.connection.clone();

    let held: Vec<_> = (0..MAX_STREAMS_PER_CONNECTION)
        .map(|n| {
            let connection = connection.clone();
            tokio::spawn(
                async move { exchange(connection, "GET", &format!("/held/{n}"), b"").await },
            )
        })
        .collect();
    daemon
        .wait_paths(|paths| paths.len() == MAX_STREAMS_PER_CONNECTION)
        .await;
    time::timeout(Duration::from_secs(5), budget_full.wait_for(|&full| full))
        .await
        .expect("the companion did not wait on the stream budget")
        .unwrap();

    let (mut send, mut recv) = connection.open_bi().await.unwrap();
    let request = Request::Http(HttpRequest {
        method: "GET".into(),
        path: "/free".into(),
        headers: vec![],
        body_bytes: 0,
    });
    write_json(&mut send, &request).await.unwrap();
    send.finish().unwrap();
    // Wait until the companion's QUIC transport has acknowledged the entire
    // waiting request without resetting it.
    let ack = time::timeout(Duration::from_secs(5), send.stopped())
        .await
        .expect("the companion did not acknowledge the waiting request")
        .unwrap();
    assert_eq!(ack, None);
    let extra = tokio::spawn(async move {
        let response: Response = read_json(&mut recv).await?;
        let body = recv.read_to_end(1 << 20).await?;
        Result::Ok((response, body))
    });
    assert!(!daemon.paths().contains(&"/free".to_owned()));

    release.add_permits(1);
    let (response, body) = time::timeout(Duration::from_secs(5), extra)
        .await
        .expect("the waiting request did not finish")
        .unwrap()
        .unwrap();
    assert_eq!(response.status, 200);
    assert_eq!(body, b"/free");
    let free = daemon
        .paths()
        .iter()
        .filter(|path| *path == "/free")
        .count();
    assert_eq!(free, 1);

    release.add_permits(MAX_STREAMS_PER_CONNECTION);
    for (n, held) in held.into_iter().enumerate() {
        let (response, body) = held.await.unwrap().unwrap();
        assert_eq!(response.status, 200);
        assert_eq!(body, format!("/held/{n}").into_bytes());
    }
}

/// Where a stand-in daemon finds the retirement signal of the companion
/// that the test connects to it after starting it.
type Signal = Arc<Mutex<Option<Arc<watch::Sender<Option<u64>>>>>>;

/// A stand-in daemon that retires the companion on `PATCH /server/iroh`: it
/// signals retirement for the request's stream, as the pairing actor does
/// before it answers, when the signal holds a companion, and answers with
/// `answer`, or never when that is `None`. `/held` requests are never
/// answered. Each confirmation's stream and bearer go to the returned
/// receiver, with the stream the retiring request named.
async fn retiring_daemon(
    answer: Option<usize>,
) -> (
    FakeDaemon,
    mpsc::UnboundedReceiver<(String, String, String)>,
    Signal,
) {
    let (confirmed, confirmations) = mpsc::unbounded_channel();
    let named = Arc::new(Mutex::new(String::new()));
    let signal: Signal = Arc::new(Mutex::new(None));
    let retire = signal.clone();
    let daemon = FakeDaemon::start(handler(move |seen: Seen| {
        let confirmed = confirmed.clone();
        let named = named.clone();
        let retire = retire.clone();
        async move {
            if seen.path == "/server/iroh" {
                let stream = seen.headers["x-albedo-iroh-stream"].clone();
                *named.lock().unwrap() = stream.clone();
                if let Some(sender) = retire.lock().unwrap().clone() {
                    sender.send_replace(Some(stream.parse().unwrap()));
                }
                let Some(bytes) = answer else {
                    std::future::pending::<()>().await;
                    unreachable!();
                };
                return (200, vec![], vec![b'r'; bytes]);
            }
            if seen.path == "/held" {
                std::future::pending::<()>().await;
            }
            if let Some(stream) = seen.path.strip_prefix("/server/iroh/delivered/") {
                let bearer = seen.headers["authorization"].clone();
                let named = named.lock().unwrap().clone();
                let _ = confirmed.send((stream.to_owned(), bearer, named));
                return (204, vec![], vec![]);
            }
            (200, vec![], b"other".to_vec())
        }
    }))
    .await;
    (daemon, confirmations, signal)
}

/// Connects a browser to a new companion of a retiring daemon with a
/// deterministic delivery deadline gate.
async fn retiring_peer_with_deadline(
    daemon: &FakeDaemon,
    signal: &Signal,
    browser: QuicTransportConfig,
) -> (Peer, DeliveryGate) {
    let (companion, gate) = Companion::start_with_delivery_deadline(daemon, browser).await;
    let peer = companion.connect().await;
    *signal.lock().unwrap() = Some(peer.retire.clone());
    (peer, gate)
}

/// Large enough that sending it takes far longer than a confirmation's trip
/// to the daemon.
const ANSWER_BYTES: usize = 16 * 1024 * 1024;

async fn retiring_request(connection: &Connection) -> (iroh::endpoint::RecvStream, Response) {
    let (mut send, mut recv) = connection.open_bi().await.unwrap();
    let request = Request::Http(HttpRequest {
        method: "PATCH".into(),
        path: "/server/iroh".into(),
        headers: vec![],
        body_bytes: 0,
    });
    write_json(&mut send, &request).await.unwrap();
    send.finish().unwrap();
    let response: Response = read_json(&mut recv).await.unwrap();
    (recv, response)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_retiring_companion_confirms_delivery_after_the_browser_has_the_answer() {
    let (daemon, mut confirmations, signal) = retiring_daemon(Some(ANSWER_BYTES)).await;
    // The browser can take the whole answer without reading it, so the
    // companion finishes writing long before the bytes arrive.
    let window = VarInt::from_u32(2 * ANSWER_BYTES as u32);
    let browser = QuicTransportConfig::builder()
        .stream_receive_window(window)
        .receive_window(window)
        .build();
    // The delivery deadline never expires, so only the browser's
    // acknowledgement of the whole answer can confirm it, however slowly a
    // loaded machine moves the bytes.
    let (peer, _gate) = retiring_peer_with_deadline(&daemon, &signal, browser).await;
    let (mut recv, response) = retiring_request(&peer.connection).await;
    assert_eq!(response.status, 200);
    let (stream, bearer, named) = time::timeout(Duration::from_secs(10), confirmations.recv())
        .await
        .expect("no confirmation")
        .unwrap();
    // The browser had every byte of the answer when the daemon heard back.
    let received = peer.connection.stats().udp_rx.bytes;
    assert!(received >= ANSWER_BYTES as u64, "{received}");
    assert_eq!(stream, named);
    assert_eq!(bearer, format!("Bearer {TOKEN}"));
    // The daemon closes the companion as soon as it hears back, and the
    // answer is still whole.
    peer.close.notify_one();
    let body = recv.read_to_end(ANSWER_BYTES * 2).await.unwrap();
    assert_eq!(body.len(), ANSWER_BYTES);
    assert!(confirmations.try_recv().is_err());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_retiring_companion_confirms_at_once_when_the_browser_is_gone() {
    let (daemon, mut confirmations, signal) = retiring_daemon(Some(ANSWER_BYTES)).await;
    let (peer, _gate) =
        retiring_peer_with_deadline(&daemon, &signal, QuicTransportConfig::builder().build()).await;
    let (_recv, _) = retiring_request(&peer.connection).await;
    peer.connection.close(0u32.into(), b"");
    // The delivery deadline never expires here, so confirmation can come only
    // from noticing that the browser closed.
    let (stream, _, named) = time::timeout(Duration::from_secs(5), confirmations.recv())
        .await
        .expect("no confirmation")
        .unwrap();
    assert_eq!(stream, named);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_retiring_companion_confirms_after_its_wait_when_the_browser_stalls() {
    let (daemon, mut confirmations, signal) = retiring_daemon(Some(ANSWER_BYTES)).await;
    let (peer, mut gate) =
        retiring_peer_with_deadline(&daemon, &signal, QuicTransportConfig::builder().build()).await;
    // The browser keeps the connection but never reads the answer.
    let (_recv, _) = retiring_request(&peer.connection).await;
    time::timeout(Duration::from_secs(5), gate.armed())
        .await
        .expect("the companion did not arm its delivery deadline");
    assert!(confirmations.try_recv().is_err());
    gate.expire();
    let (stream, _, named) = time::timeout(Duration::from_secs(10), confirmations.recv())
        .await
        .expect("no confirmation")
        .unwrap();
    assert_eq!(stream, named);
}

/// How a browser in `admission` makes its proof.
#[derive(Clone, Copy)]
enum Proof {
    /// Signed by the signer, on the connection it is sent on.
    Genuine,
    /// Signed by another key, so it does not prove possession of the signer.
    Forged,
    /// Signed by the signer on an earlier connection to the same companion,
    /// then sent on a new one: a recorded sign-in played back.
    Replayed,
}

/// Runs one admission of a browser holding `signer` against a companion of
/// `daemon`, with a proof made as `proof` says. Returns the grant the browser
/// read.
async fn admission(
    daemon: &FakeDaemon,
    signer: &SecretKey,
    purpose: Purpose,
    proof: Proof,
) -> Grant {
    let server = listener().await;
    let client = Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::Disabled)
        .bind()
        .await
        .unwrap();
    let daemon_id = server.id();
    let address = server.addr();
    let (_retire, retiring) = watch::channel(None);
    let shared = Shared::new(Arc::new(Daemon::new(daemon.port, TOKEN).unwrap()), retiring);
    let replayed = matches!(proof, Proof::Replayed);
    let serving = tokio::spawn(shared.accept(server.clone(), parse_relay(RELAY).unwrap()));
    // For `Proof::Replayed`, the earlier connection stays open so its session
    // is still live when its proof is played back.
    let earlier = if replayed {
        Some(client.connect(address.clone(), ALPN).await.unwrap())
    } else {
        None
    };
    let connection = client.connect(address, ALPN).await.unwrap();
    let hello = Hello {
        signer: signer.public(),
        purpose,
    };
    let message =
        proof_message(earlier.as_ref().unwrap_or(&connection), daemon_id, &hello).unwrap();
    let key = match proof {
        Proof::Forged => SecretKey::generate(),
        Proof::Genuine | Proof::Replayed => signer.clone(),
    };
    let sign_in = SignIn {
        hello,
        proof: key.sign(&message),
    };
    let (mut send, mut recv) = connection.open_bi().await.unwrap();
    write_json(&mut send, &sign_in).await.unwrap();
    send.finish().unwrap();
    let grant = read_json(&mut recv).await.unwrap();
    connection.close(0u32.into(), b"");
    if let Some(earlier) = earlier {
        earlier.close(0u32.into(), b"");
    }
    client.close().await;
    server.close().await;
    let _ = time::timeout(Duration::from_secs(5), serving).await;
    grant
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_forged_or_replayed_proof_is_denied_before_the_daemon_hears_of_it() {
    // The stand-in daemon accepts every grant callback, so only the proof
    // check stands between a bad proof and an accepted grant.
    let daemon = FakeDaemon::start(handler(|_| async { (204, vec![], vec![]) })).await;
    let callbacks = || {
        daemon
            .seen
            .lock()
            .unwrap()
            .iter()
            .filter(|seen| seen.path.ends_with("/connected") || seen.path == "/server/iroh/redeem")
            .count()
    };
    let signer = SecretKey::generate();
    let pair = || Purpose::Pair {
        code: "code".into(),
        name: None,
    };
    for proof in [Proof::Forged, Proof::Replayed] {
        assert_eq!(
            admission(&daemon, &signer, Purpose::Connect, proof).await,
            Grant::Denied
        );
        assert_eq!(
            admission(&daemon, &signer, pair(), proof).await,
            Grant::Denied
        );
    }
    assert_eq!(callbacks(), 0);
    // The same exchange with a genuine proof reaches the daemon.
    assert_eq!(
        admission(&daemon, &signer, Purpose::Connect, Proof::Genuine).await,
        Grant::Accepted
    );
    assert_eq!(
        admission(&daemon, &signer, pair(), Proof::Genuine).await,
        Grant::Accepted
    );
    assert_eq!(callbacks(), 2);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn long_lived_streams_never_take_the_handlers_short_requests_need() {
    // The daemon accepts each socket and keeps it open, so each one keeps
    // its handler for the whole test.
    let daemon = FakeDaemon::start(handler(|seen: Seen| async move {
        if seen.path.starts_with("/events/") {
            let key = seen.headers.get("sec-websocket-key").cloned();
            return (101, upgrade(&key.unwrap_or_default()), vec![]);
        }
        (200, vec![], seen.path.into_bytes())
    }))
    .await;
    let peer = admitted_connection(&daemon).await;
    let connection = peer.connection.clone();
    let mut held = Vec::new();
    for n in 0..MAX_LONG_STREAMS_PER_CONNECTION {
        held.push(
            socket(connection.clone(), &format!("/events/{n}"))
                .await
                .unwrap(),
        );
    }
    daemon
        .wait_paths(|paths| paths.len() == MAX_LONG_STREAMS_PER_CONNECTION)
        .await;
    // One more long-lived stream is refused at once instead of waiting.
    let (_send, mut recv) = socket(connection.clone(), "/events/over").await.unwrap();
    let refused: Response = time::timeout(Duration::from_secs(10), read_json(&mut recv))
        .await
        .expect("the stream past the budget was not answered")
        .unwrap();
    assert_eq!(refused.status, 503);
    assert!(!daemon.paths().contains(&"/events/over".to_owned()));
    // Short requests still have every one of their handlers.
    let short: Vec<_> = (0..MAX_STREAMS_PER_CONNECTION)
        .map(|n| {
            let connection = connection.clone();
            tokio::spawn(
                async move { exchange(connection, "GET", &format!("/free/{n}"), b"").await },
            )
        })
        .collect();
    for (n, request) in short.into_iter().enumerate() {
        let (response, body) = time::timeout(Duration::from_secs(10), request)
            .await
            .expect("a short request waited behind the sockets")
            .unwrap()
            .unwrap();
        assert_eq!(response.status, 200);
        assert_eq!(body, format!("/free/{n}").into_bytes());
    }
    drop(held);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn retiring_cancels_every_stream_but_the_one_it_drains() {
    let (daemon, mut confirmations, signal) = retiring_daemon(Some(64)).await;
    let companion = Companion::start(&daemon, QuicTransportConfig::builder().build()).await;
    *signal.lock().unwrap() = Some(companion.retire.clone());
    let peer = companion.connect().await;
    let other = companion.connect().await;
    // Streams in flight on both connections when the retirement comes.
    let held = tokio::spawn(exchange(peer.connection.clone(), "GET", "/held", b""));
    let elsewhere = tokio::spawn(exchange(other.connection.clone(), "GET", "/held", b""));
    let held_socket = socket(peer.connection.clone(), "/held").await.unwrap();
    daemon
        .wait_paths(|paths| paths.iter().filter(|path| *path == "/held").count() == 3)
        .await;

    let (mut recv, response) = retiring_request(&peer.connection).await;
    assert_eq!(response.status, 200);
    assert_eq!(recv.read_to_end(1024).await.unwrap(), vec![b'r'; 64]);
    let (stream, _, named) = time::timeout(Duration::from_secs(10), confirmations.recv())
        .await
        .expect("no confirmation")
        .unwrap();
    assert_eq!(stream, named);
    // Everything else was cancelled, on this connection and the other one.
    for request in [held, elsewhere] {
        let outcome = time::timeout(Duration::from_secs(10), request)
            .await
            .expect("a stream outlived the retirement")
            .unwrap();
        assert!(outcome.is_err(), "{outcome:?}");
    }
    let (_send, mut held_socket) = held_socket;
    let read: Result<Response> =
        time::timeout(Duration::from_secs(10), read_json(&mut held_socket))
            .await
            .expect("the socket outlived the retirement");
    assert!(read.is_err());
    time::timeout(Duration::from_secs(10), other.connection.closed())
        .await
        .expect("the other connection stayed open");
    // The connection that carried the answer stays up, but serves nothing.
    assert!(peer.connection.close_reason().is_none());
    let late = time::timeout(
        Duration::from_millis(500),
        exchange(peer.connection.clone(), "GET", "/late", b""),
    )
    .await;
    assert!(!matches!(late, Ok(Ok(_))), "{late:?}");
    assert!(!daemon.paths().contains(&"/late".to_owned()));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_retirement_that_lands_as_the_answer_ends_is_still_confirmed() {
    // The retirement reaches the helper apart from the answer, so it can land
    // after the stream's last look at it, in the poll that ends the exchange.
    let (daemon, mut confirmations, _signal) = retiring_daemon(Some(64)).await;
    let companion =
        Companion::start_retiring_on_answer(&daemon, QuicTransportConfig::builder().build(), true)
            .await;
    let peer = companion.connect().await;
    let (mut recv, response) = retiring_request(&peer.connection).await;
    assert_eq!(response.status, 200);
    assert_eq!(recv.read_to_end(1024).await.unwrap(), vec![b'r'; 64]);
    let (stream, _, named) = time::timeout(Duration::from_secs(10), confirmations.recv())
        .await
        .expect("no confirmation")
        .unwrap();
    assert_eq!(stream, named);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_retiring_answer_without_headers_still_confirms_by_the_deadline() {
    // The daemon signals retirement and then never sends response headers.
    let (daemon, mut confirmations, signal) = retiring_daemon(None).await;
    let (peer, mut gate) =
        retiring_peer_with_deadline(&daemon, &signal, QuicTransportConfig::builder().build()).await;
    let opened = tokio::spawn({
        let connection = peer.connection.clone();
        async move { retiring_request(&connection).await }
    });
    time::timeout(Duration::from_secs(5), gate.armed())
        .await
        .expect("the companion did not arm its delivery deadline");
    assert!(confirmations.try_recv().is_err());
    gate.expire();
    let (stream, _, named) = time::timeout(Duration::from_secs(10), confirmations.recv())
        .await
        .expect("no confirmation")
        .unwrap();
    assert_eq!(stream, named);
    opened.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v3_streams_a_large_post_and_frames_companion_problems() {
    let daemon = FakeDaemon::start(handler(
        |seen: Seen| async move { (200, vec![], seen.body) },
    ))
    .await;
    let companion = Companion::start(&daemon, QuicTransportConfig::builder().build()).await;
    let peer = companion.connect_with(ALPN_ZSTD).await;
    let data = b"abc".repeat(CHUNK_SIZE + 1);
    let (response, body) = exchange(peer.connection.clone(), "POST", "/echo", &data)
        .await
        .unwrap();
    assert_eq!(response.status, 200);
    assert!(
        response
            .headers
            .contains(&("content-length".into(), data.len().to_string()))
    );
    assert!(body == data);
    let stats = peer.connection.stats();
    assert!(stats.udp_tx.bytes < data.len() as u64);
    assert!(stats.udp_rx.bytes < data.len() as u64);

    let (response, body) = exchange(peer.connection, "GET", "/invalid//path", b"")
        .await
        .unwrap();
    assert_eq!(response.status, 403);
    let problem: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(problem["code"], "iroh_path_invalid");
}

/// A response body as it crosses the browser's stream, in reads of at most
/// 4 KiB, counted.
struct Wire<'a> {
    recv: &'a mut iroh::endpoint::RecvStream,
    reads: usize,
    bytes: usize,
}

impl<'a> Wire<'a> {
    fn new(recv: &'a mut iroh::endpoint::RecvStream) -> Self {
        Self {
            recv,
            reads: 0,
            bytes: 0,
        }
    }
}

impl coding::Source for Wire<'_> {
    type Error = iroh::endpoint::ReadError;

    async fn receive(&mut self, framed: bool) -> std::result::Result<Option<Vec<u8>>, Self::Error> {
        assert!(!framed);
        let mut chunk = vec![0; 4096];
        let count = self.recv.read(&mut chunk).await?;
        Ok(count.map(|count| {
            self.reads += 1;
            self.bytes += count;
            chunk.truncate(count);
            chunk
        }))
    }
    fn canceled(&self) -> bool {
        false
    }
    async fn pause(&mut self) {
        tokio::task::yield_now().await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_zstd_answer_crosses_the_companion_coded_and_decodes() {
    // Several blocks, so the body reaches the browser in many reads.
    let json: Vec<u8> = (0..40_000)
        .flat_map(|n| format!("{{\"key\":\"setting-{n}\",\"value\":{}}},", n * 7).into_bytes())
        .collect();
    let coded = ruzstd::encoding::compress_to_vec(
        json.as_slice(),
        ruzstd::encoding::CompressionLevel::Fastest,
    );
    let answer = coded.clone();
    let daemon = FakeDaemon::start(handler(move |seen: Seen| {
        let answer = answer.clone();
        async move {
            let zstd = seen.headers.get("accept-encoding").map(String::as_str) == Some("zstd");
            let mut headers = vec![("content-type".into(), "application/json".into())];
            if zstd {
                headers.push(("content-encoding".into(), "zstd".into()));
            }
            (
                200,
                headers,
                if zstd { answer } else { b"identity".to_vec() },
            )
        }
    }))
    .await;
    let companion = Companion::start(&daemon, QuicTransportConfig::builder().build()).await;
    let peer = companion.connect_with(ALPN_ZSTD).await;

    let request = |path: &str, accept: &str| {
        let mut headers = vec![("accept".to_owned(), accept.to_owned())];
        coding::ask(&mut headers);
        Request::Http(HttpRequest {
            method: "GET".into(),
            path: path.into(),
            headers,
            body_bytes: 0,
        })
    };
    let (mut send, mut recv) = peer.connection.open_bi().await.unwrap();
    write_json(&mut send, &request("/settings", "application/json"))
        .await
        .unwrap();
    send.finish().unwrap();
    let mut response: Response = read_json(&mut recv).await.unwrap();
    assert_eq!(response.status, 200);
    let length = ("content-length".to_owned(), coded.len().to_string());
    assert!(response.headers.contains(&length), "{:?}", response.headers);
    // The bindings' own body reader, as `IrohRequest` uses it.
    let mut reader = coding::Body::new(&mut response.headers, true);
    assert!(!response.headers.contains(&length));
    assert!(
        !response
            .headers
            .iter()
            .any(|(name, _)| name == "content-encoding")
    );
    let mut wire = Wire::new(&mut recv);
    let mut body = Vec::new();
    while let Some(bytes) = reader.read(&mut wire).await.unwrap() {
        body.extend_from_slice(&bytes);
    }
    assert_eq!(wire.bytes, coded.len());
    assert!(wire.reads > 1);
    assert!(
        body == json,
        "decoded {} of {} bytes",
        body.len(),
        json.len()
    );
    let seen = daemon.seen.lock().unwrap().clone();
    let asked = |path: &str| {
        seen.iter()
            .find(|seen| seen.path == path)
            .map(|seen| seen.headers.get("accept-encoding").cloned())
    };
    assert_eq!(asked("/settings"), Some(Some("zstd".into())));
}

/// Whether a client offering `alpn` sees `protocol_refused` from a companion
/// endpoint that takes up its connection, or, with `refuse`, turns it away
/// like an arrival that finds the admission line full.
async fn refused_protocol(alpn: &'static [u8], refuse: bool) -> bool {
    let server = listener().await;
    let client = Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::Disabled)
        .bind()
        .await
        .unwrap();
    let serving = tokio::spawn({
        let server = server.clone();
        async move {
            let incoming = server.accept().await.unwrap();
            if refuse {
                incoming.refuse();
            } else {
                let _ = incoming.await;
            }
        }
    });
    let error = client.connect(server.addr(), alpn).await.unwrap_err();
    serving.await.unwrap();
    client.close().await;
    server.close().await;
    protocol_refused(&error)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_another_protocol_version_counts_as_refused_protocol() {
    // The page reloads for a newer build when the companion refuses its
    // protocol, so a full admission line, which refuses the connection too,
    // must not look the same.
    assert!(refused_protocol(b"albedo/web/1", false).await);
    assert!(!refused_protocol(ALPN, true).await);
}
