use std::{
    env,
    pin::Pin,
    str::FromStr,
    task::{Context, Poll},
    time::Duration,
};

use albedo_iroh::{
    CHUNK_SIZE, Headers, HttpRequest, MAX_BODY, MAX_SOCKET_MESSAGE, Response, Result, SocketKind,
    SocketMessage, read_socket_message, write_json, write_socket_message,
};
use futures_util::{SinkExt, StreamExt, stream};
use http::{HeaderMap, HeaderName, HeaderValue, Method, Uri, header};
use iroh::endpoint::{RecvStream, SendStream};
use tokio::{
    io::{AsyncRead, AsyncReadExt, ReadBuf},
    sync::watch,
    time,
};
use tokio_websockets::{ClientBuilder, Config, Limits, Message};

use super::routes::valid_path;

const UPLOAD_IDLE_TIMEOUT: Duration = Duration::from_secs(10);
/// Total time for one request body. A full `MAX_BODY` upload fits at about
/// 37 KB/s, so only a body that trickles in to hold the stream reaches it.
const UPLOAD_TOTAL_TIMEOUT: Duration = Duration::from_mins(30);
const RESPONSE_HEADERS_TIMEOUT: Duration = Duration::from_secs(60);
const SIGNER_HEADER: &str = "x-albedo-iroh-signer";
/// Names the stream that carries a forwarded request, so the daemon can name
/// the one answer a retiring companion must still deliver.
const STREAM_HEADER: &str = "x-albedo-iroh-stream";
/// Names the relay through which the browser's connection reached this
/// companion, so the daemon can tell a connection through a relay it is
/// moving to from one through the relay in use.
const RELAY_HEADER: &str = "x-albedo-iroh-relay";

pub struct Daemon {
    client: reqwest::Client,
    port: u16,
    authorization: HeaderValue,
}

impl Daemon {
    pub fn from_env() -> Result<Self> {
        let port = env::var("ALBEDO_IROH_DAEMON_PORT")?.parse::<u16>()?;
        let token = env::var("ALBEDO_IROH_TOKEN")?;
        Self::new(port, &token)
    }

    pub fn new(port: u16, token: &str) -> Result<Self> {
        if port == 0 || token.is_empty() {
            return Err("missing private daemon endpoint".into());
        }
        // The endpoint is fixed to loopback. Redirects and environment proxies
        // must never move the scoped bearer to another destination.
        // Iroh also uses reqwest and enables its TLS stack without a default provider.
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = reqwest::Client::builder()
            .http1_only()
            // This client only speaks plaintext to the daemon.
            .tls_certs_only([])
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(3))
            .build()?;
        let mut authorization = HeaderValue::from_str(&format!("Bearer {token}"))?;
        authorization.set_sensitive(true);
        Ok(Self {
            client,
            port,
            authorization,
        })
    }

    pub fn control(&self, method: Method, path: &str) -> reqwest::RequestBuilder {
        self.client
            .request(method, self.url("http", path))
            .header(header::AUTHORIZATION, self.authorization.clone())
    }

    fn url(&self, scheme: &str, path: &str) -> String {
        format!("{scheme}://127.0.0.1:{}{path}", self.port)
    }

    /// Forwards one request from `signer`, which arrived through `relay` on
    /// `stream`, and writes its answer to `send`.
    pub async fn http(
        &self,
        signer: &str,
        relay: &str,
        stream: u64,
        request: HttpRequest,
        send: &mut SendStream,
        recv: RecvStream,
        compressed: bool,
    ) -> Result<()> {
        let method = Method::from_bytes(request.method.as_bytes())?;
        let uri = Uri::from_str(&request.path)?;
        if !valid_path(&uri) {
            write_problem(
                send,
                403,
                "iroh_path_invalid",
                "The request path is invalid.",
                compressed,
            )
            .await?;
            return Ok(());
        }
        if request.body_bytes > MAX_BODY {
            write_problem(
                send,
                413,
                "body_too_large",
                "Request body exceeds the transport limit.",
                compressed,
            )
            .await?;
            return Ok(());
        }
        let framed = compressed && !albedo_iroh::wire::encoded(&request.headers);
        let headers = self.forwarded_headers(signer, relay, stream, request.headers)?;
        let mut upstream = self
            .client
            .request(method, self.url("http", &request.path))
            .headers(headers);
        let (progress, upload_progress) = watch::channel(request.body_bytes == 0);
        if request.body_bytes > 0 {
            upstream = upstream
                .header(header::CONTENT_LENGTH, request.body_bytes)
                .body(reqwest::Body::wrap_stream(upload(
                    recv,
                    request.body_bytes,
                    framed,
                    progress,
                )));
        }

        let response = tokio::select! {
            biased;
            response = upstream.send() => if let Ok(response) = response {
                response
            } else {
                write_problem(
                    send,
                    502,
                    "daemon_unavailable",
                    "The companion could not complete the request to the Albedo daemon.",
                    compressed,
                ).await?;
                return Ok(());
            },
            timeout = upstream_timeout(upload_progress) => {
                let (status, code, detail) = match timeout {
                    UpstreamTimeout::Upload => (
                        408,
                        "upload_timeout",
                        "The companion stopped receiving the request body.",
                    ),
                    UpstreamTimeout::Headers => (
                        504,
                        "daemon_timeout",
                        "The Albedo daemon did not send response headers in time.",
                    ),
                };
                write_problem(send, status, code, detail, compressed).await?;
                return Ok(());
            },
        };
        let status = response.status().as_u16();
        let headers = response
            .headers()
            .iter()
            .filter_map(|(name, value)| {
                if !response_header_allowed(name) {
                    return None;
                }
                Some((name.as_str().to_owned(), value.to_str().ok()?.to_owned()))
            })
            .collect();
        let framed = compressed && !albedo_iroh::wire::encoded(&headers);
        write_json(send, &Response { status, headers }).await?;

        let mut body = response.bytes_stream();
        while let Some(chunk) = body.next().await {
            albedo_iroh::wire::write_body_chunk(send, &chunk?, framed).await?;
        }
        Ok(())
    }

    /// The headers of a request forwarded to the daemon: the peer's headers
    /// that the allowlist names, then the companion's bearer, the proven
    /// signer, the relay, and the stream, which replace any value the peer
    /// sent.
    fn forwarded_headers(
        &self,
        signer: &str,
        relay: &str,
        stream: u64,
        peer: Headers,
    ) -> Result<HeaderMap> {
        let mut headers = HeaderMap::new();
        for (name, value) in peer {
            let name = HeaderName::from_bytes(name.as_bytes())?;
            if request_header_allowed(&name) {
                headers.append(name, HeaderValue::from_str(&value)?);
            }
        }
        headers.insert(header::AUTHORIZATION, self.authorization.clone());
        headers.insert(
            HeaderName::from_static(SIGNER_HEADER),
            HeaderValue::from_str(signer)?,
        );
        headers.insert(HeaderName::from_static(STREAM_HEADER), stream.into());
        headers.insert(
            HeaderName::from_static(RELAY_HEADER),
            HeaderValue::from_str(relay)?,
        );
        Ok(headers)
    }

    pub async fn socket(
        &self,
        signer: &str,
        path: String,
        send: &mut SendStream,
        mut recv: RecvStream,
        compressed: bool,
    ) -> Result<()> {
        if !valid_path(&Uri::from_str(&path)?) {
            return write_problem(
                send,
                403,
                "iroh_path_invalid",
                "The request path is invalid.",
                compressed,
            )
            .await;
        }
        let upstream = ClientBuilder::new()
            .uri(&self.url("ws", &path))?
            .add_header(header::AUTHORIZATION, self.authorization.clone())?
            .add_header(
                HeaderName::from_static(SIGNER_HEADER),
                HeaderValue::from_str(signer)?,
            )?
            .config(Config::default().frame_size(CHUNK_SIZE))
            .limits(Limits::default().max_payload_len(Some(MAX_SOCKET_MESSAGE)));
        let (socket, _) = time::timeout(Duration::from_secs(5), upstream.connect()).await??;
        write_json(
            send,
            &Response {
                status: 101,
                headers: vec![],
            },
        )
        .await?;
        let (mut input, mut output) = socket.split();
        let browser_to_daemon = async {
            while let Some(message) = read_socket_message(&mut recv, compressed).await? {
                let message = match message {
                    SocketMessage::Text(text) => Message::text(text),
                    SocketMessage::Binary(bytes) => Message::binary(bytes),
                };
                input.send(message).await?;
            }
            Ok(())
        };
        let daemon_to_browser = async {
            // Poll through EOF so the WebSocket can flush its close acknowledgment.
            while let Some(message) = output.next().await {
                let message = message?;
                let kind = if message.is_text() {
                    SocketKind::Text
                } else if message.is_binary() {
                    SocketKind::Binary
                } else {
                    continue;
                };
                write_socket_message(send, kind, message.as_payload().as_ref(), compressed).await?;
            }
            Ok(())
        };
        tokio::select! {
            result = browser_to_daemon => result,
            result = daemon_to_browser => result,
        }
    }
}

enum UpstreamTimeout {
    Upload,
    Headers,
}

async fn upstream_timeout(mut progress: watch::Receiver<bool>) -> UpstreamTimeout {
    let upload_deadline = time::Instant::now() + UPLOAD_TOTAL_TIMEOUT;
    while !*progress.borrow_and_update() {
        let idle_deadline = time::Instant::now() + UPLOAD_IDLE_TIMEOUT;
        let changed =
            time::timeout_at(idle_deadline.min(upload_deadline), progress.changed()).await;
        // Progress that arrives with the total deadline must not win the race.
        if time::Instant::now() >= upload_deadline {
            return UpstreamTimeout::Upload;
        }
        match changed {
            Ok(Ok(())) => (),
            // The upstream can stop polling a body before sending its final status.
            Ok(Err(_)) => break,
            Err(_) => return UpstreamTimeout::Upload,
        }
    }
    time::sleep(RESPONSE_HEADERS_TIMEOUT).await;
    UpstreamTimeout::Headers
}

// One block can take longer than the idle timeout on a slow link.
// Reset the timer as bytes arrive, not just when the block is complete.
struct UploadReader<R> {
    recv: R,
    progress: watch::Sender<bool>,
}

impl<R: AsyncRead + Unpin> AsyncRead for UploadReader<R> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let result = Pin::new(&mut self.recv).poll_read(cx, buf);
        if buf.filled().len() != before {
            self.progress.send_replace(false);
        }
        result
    }
}

fn upload(
    recv: impl AsyncRead + Unpin,
    bytes: usize,
    framed: bool,
    progress: watch::Sender<bool>,
) -> impl futures_util::Stream<Item = Result<Vec<u8>>> {
    let reader = UploadReader { recv, progress };
    stream::try_unfold((reader, bytes), move |(mut reader, remaining)| async move {
        if remaining == 0 {
            return Ok(None);
        }
        let chunk = albedo_iroh::wire::read_body_chunk(&mut reader, framed, remaining)
            .await?
            .ok_or("incomplete HTTP request body")?;
        let remaining = remaining - chunk.len();
        if remaining == 0 {
            // reqwest may stop polling after it receives the declared length.
            if framed && reader.read(&mut [0]).await? != 0 {
                return Err("trailing HTTP request body bytes".into());
            }
            reader.progress.send_replace(true);
        }
        Ok(Some((chunk, (reader, remaining))))
    })
}

pub async fn write_problem(
    send: &mut SendStream,
    status: u16,
    code: &str,
    detail: &str,
    compressed: bool,
) -> Result<()> {
    let headers = vec![("content-type".into(), "application/problem+json".into())];
    write_json(send, &Response { status, headers }).await?;
    let body = serde_json::to_vec(&serde_json::json!({
        "type": "about:blank",
        "title": code,
        "status": status,
        "code": code,
        "detail": detail,
    }))?;
    albedo_iroh::wire::write_body_chunk(send, &body, compressed).await
}

fn request_header_allowed(name: &HeaderName) -> bool {
    matches!(
        name.as_str(),
        "accept"
            | "accept-encoding"
            | "content-type"
            | "if-match"
            | "if-none-match"
            | "last-event-id"
            | "range"
            | "if-range"
    )
}

fn response_header_allowed(name: &HeaderName) -> bool {
    matches!(
        name.as_str(),
        "content-type"
            | "content-encoding"
            | "content-length"
            | "content-disposition"
            | "content-range"
            | "accept-ranges"
            | "etag"
            | "last-modified"
            | "retry-after"
    )
}

#[cfg(test)]
mod tests {
    use super::{
        Daemon, RELAY_HEADER, SIGNER_HEADER, STREAM_HEADER, UPLOAD_TOTAL_TIMEOUT, UpstreamTimeout,
        request_header_allowed, upstream_timeout,
    };
    use futures_util::{TryStreamExt, poll};
    use http::{HeaderMap, HeaderName, header};
    use proptest::prelude::*;
    use std::{pin::pin, task::Poll, time::Duration};
    use tokio::{sync::watch, time};

    const TOKEN: &str = "test-scoped-token";
    const SIGNER: &str = "4f3c0a7b9e1d2c5f6a8b0c1d2e3f405162738495a6b7c8d9e0f1a2b3c4d5e6f7";
    const RELAY: &str = "https://relay.example.org/";

    const HEADER_NAMES: &[&str] = &[
        "authorization",
        "x-albedo-iroh-signer",
        "x-albedo-iroh-stream",
        "x-albedo-iroh-relay",
        "host",
        "origin",
        "upgrade",
        "connection",
        "transfer-encoding",
        "content-length",
        "cookie",
        "forwarded",
        "x-forwarded-for",
        "proxy-authorization",
        "te",
        "expect",
        "accept",
        "accept-encoding",
        "content-type",
        "if-match",
        "if-none-match",
        "last-event-id",
        "range",
        "if-range",
        "x-custom",
    ];

    fn text(max: usize) -> impl Strategy<Value = String> {
        const PIECES: &[&str] = &[
            "a",
            "Z",
            "0",
            "-",
            "_",
            ".",
            "/",
            " ",
            "\"",
            "\\",
            "\0",
            "\n",
            "\t",
            "\u{7f}",
            ",",
            ":",
            "{",
            "}",
            "é",
            "→",
            "\u{1f600}",
            "\u{2028}",
            "%",
            "=",
        ];
        prop::collection::vec(prop::sample::select(PIECES), 0..=max)
            .prop_map(|pieces| pieces.concat())
    }

    fn cased_header_name() -> impl Strategy<Value = String> {
        (prop::sample::select(HEADER_NAMES), any::<u32>()).prop_map(|(name, upper_mask)| {
            name.chars()
                .enumerate()
                .map(|(i, c)| {
                    if i < 32 && ((upper_mask >> i) & 1) != 0 {
                        c.to_ascii_uppercase()
                    } else {
                        c
                    }
                })
                .collect()
        })
    }

    /// A header name a peer might send, in any case, sometimes malformed.
    fn header_name() -> impl Strategy<Value = String> {
        const ODD: &[&str] = &[" ", "\t", "\n", "\r", "\0", ":", "é", "\u{7f}"];
        (
            cased_header_name(),
            prop_oneof![11 => Just(None), 1 => (any::<usize>(), prop::sample::select(ODD)).prop_map(Some)],
            prop_oneof![19 => Just(false), 1 => Just(true)],
        )
            .prop_map(|(mut name, insertion, clear)| {
                if let Some((at, odd)) = insertion {
                    let at = at % (name.len() + 1);
                    name.insert_str(at, odd);
                }
                if clear {
                    name.clear();
                }
                name
            })
    }

    fn header_value() -> impl Strategy<Value = String> {
        prop_oneof![
            text(8).prop_map(|token| format!("Bearer {token}")),
            Just(SIGNER.chars().rev().collect()),
            text(20),
            Just("application/json".into()),
        ]
    }

    fn valid_header_value() -> impl Strategy<Value = String> {
        let token = prop::collection::vec(
            prop::sample::select(b"abcdefghijklmnopqrstuvwxyz0123456789-_."),
            0..=12,
        )
        .prop_map(|bytes| String::from_utf8(bytes).expect("ASCII token"));
        prop_oneof![
            token.clone().prop_map(|v| format!("Bearer {v}")),
            Just(SIGNER.chars().rev().collect()),
            token,
            Just("application/json".into()),
        ]
    }

    fn assert_forwarded_only_companions_credentials(
        headers: &HeaderMap,
        peer: &[(String, String)],
    ) -> std::result::Result<(), TestCaseError> {
        let signer_header = HeaderName::from_static(SIGNER_HEADER);
        let stream_header = HeaderName::from_static(STREAM_HEADER);
        let relay_header = HeaderName::from_static(RELAY_HEADER);
        let all = |name: &HeaderName| -> Vec<&[u8]> {
            headers
                .get_all(name)
                .iter()
                .map(http::HeaderValue::as_bytes)
                .collect()
        };
        let bearer = format!("Bearer {TOKEN}");
        prop_assert_eq!(
            all(&header::AUTHORIZATION),
            [bearer.as_bytes()],
            "{:?}",
            peer
        );
        prop_assert_eq!(all(&signer_header), [SIGNER.as_bytes()], "{:?}", peer);
        prop_assert_eq!(all(&stream_header), [b"41"], "{:?}", peer);
        prop_assert_eq!(all(&relay_header), [RELAY.as_bytes()], "{:?}", peer);
        for name in headers.keys() {
            if *name == header::AUTHORIZATION
                || *name == signer_header
                || *name == stream_header
                || *name == relay_header
            {
                continue;
            }
            prop_assert!(request_header_allowed(name), "{name} from {peer:?}");
            let sent: Vec<&[u8]> = peer
                .iter()
                .filter(|(sent, _)| sent.eq_ignore_ascii_case(name.as_str()))
                .map(|(_, value)| value.as_bytes())
                .collect();
            prop_assert_eq!(all(name), sent, "{} from {:?}", name, peer);
        }
        for forbidden in [
            header::HOST,
            header::ORIGIN,
            header::UPGRADE,
            header::CONNECTION,
            header::TRANSFER_ENCODING,
            header::CONTENT_LENGTH,
            header::COOKIE,
            header::FORWARDED,
            header::PROXY_AUTHORIZATION,
        ] {
            prop_assert!(
                !headers.contains_key(&forbidden),
                "{forbidden} from {peer:?}"
            );
        }
        Ok(())
    }

    proptest! {
        #![proptest_config(crate::property::config(1000))]

        #[test]
        fn valid_forwarded_requests_carry_only_the_companions_credentials(
            peer in prop::collection::vec((cased_header_name(), valid_header_value()), 0..10),
        ) {
            let daemon = Daemon::new(4321, TOKEN).unwrap();
            let headers = daemon
                .forwarded_headers(SIGNER, RELAY, 41, peer.clone())
                .expect("valid peer headers");
            assert_forwarded_only_companions_credentials(&headers, &peer)?;
        }

        #[test]
        fn forwarded_requests_carry_only_the_companions_credentials(
            peer in prop::collection::vec((header_name(), header_value()), 0..10),
        ) {
            let daemon = Daemon::new(4321, TOKEN).unwrap();
            let Ok(headers) = daemon.forwarded_headers(SIGNER, RELAY, 41, peer.clone()) else {
                // A malformed header refuses the whole request.
                return Ok(());
            };
            assert_forwarded_only_companions_credentials(&headers, &peer)?;
        }
    }

    #[tokio::test]
    async fn framed_upload_requires_the_declared_decoded_length_and_eof() {
        let body = vec![b'x'; super::CHUNK_SIZE + 1024];
        let mut wire = Vec::new();
        albedo_iroh::wire::write_body_chunk(&mut wire, &body, true)
            .await
            .unwrap();
        let read = |length| {
            let (progress, _) = watch::channel(false);
            super::upload(&wire[..], length, true, progress).try_concat()
        };
        assert_eq!(read(body.len()).await.unwrap(), body);
        // The second block is extra, expands past the budget, or ends too soon.
        for length in [super::CHUNK_SIZE, body.len() - 1, body.len() + 1] {
            assert!(read(length).await.is_err(), "declared {length} bytes");
        }
    }

    #[tokio::test]
    async fn partial_upload_blocks_reset_the_idle_timer_without_finishing_the_body() {
        use tokio::io::AsyncWriteExt;

        let (mut send, recv) = tokio::io::duplex(64);
        let (progress, mut updates) = watch::channel(false);
        let mut body = pin!(super::upload(recv, 3, true, progress).try_concat());
        let mut block = Vec::new();
        albedo_iroh::wire::write_block(&mut block, b"abc")
            .await
            .unwrap();
        for piece in [&block[..2], &block[2..]] {
            send.write_all(piece).await.unwrap();
            assert!(poll!(body.as_mut()).is_pending());
            assert!(updates.has_changed().unwrap());
            assert!(!*updates.borrow_and_update());
        }
        drop(send);
        assert_eq!(body.await.unwrap(), b"abc");
        assert!(*updates.borrow());
    }

    #[tokio::test(start_paused = true)]
    async fn slow_upload_gets_separate_time_for_response_headers() {
        let started = time::Instant::now();
        let (progress, receive) = watch::channel(false);
        let upload = async {
            for _ in 0..7 {
                time::sleep(Duration::from_secs(8)).await;
                progress.send_replace(false);
            }
            time::sleep(Duration::from_secs(8)).await;
            progress.send_replace(true);
        };

        let (timeout, ()) = tokio::join!(upstream_timeout(receive), upload);

        assert!(matches!(timeout, UpstreamTimeout::Headers));
        assert_eq!(started.elapsed(), Duration::from_secs(124));
    }

    #[tokio::test(start_paused = true)]
    async fn trickling_upload_stops_at_the_total_deadline() {
        let started = time::Instant::now();
        let (progress, receive) = watch::channel(false);
        // The trickle outlasts the deadline, then stalls so a missing deadline still ends.
        let trickle = async {
            while started.elapsed() < UPLOAD_TOTAL_TIMEOUT * 2 {
                time::sleep(Duration::from_secs(7)).await;
                progress.send_replace(false);
            }
            std::future::pending::<()>().await;
        };

        let timeout = tokio::select! {
            timeout = upstream_timeout(receive) => timeout,
            () = trickle => unreachable!(),
        };

        assert!(matches!(timeout, UpstreamTimeout::Upload));
        assert_eq!(started.elapsed(), UPLOAD_TOTAL_TIMEOUT);
    }

    #[tokio::test(start_paused = true)]
    async fn total_deadline_wins_over_progress_that_arrives_with_it() {
        let started = time::Instant::now();
        let (progress, receive) = watch::channel(false);
        let mut timeout = pin!(upstream_timeout(receive));
        assert!(poll!(timeout.as_mut()).is_pending());
        let step = Duration::from_secs(7);
        while started.elapsed() + step < UPLOAD_TOTAL_TIMEOUT {
            time::advance(step).await;
            progress.send_replace(false);
            assert!(poll!(timeout.as_mut()).is_pending());
        }
        // The deadline timer and the final chunk are both ready at the next poll.
        time::advance(UPLOAD_TOTAL_TIMEOUT.checked_sub(started.elapsed()).unwrap()).await;
        progress.send_replace(true);
        assert!(matches!(
            poll!(timeout.as_mut()),
            Poll::Ready(UpstreamTimeout::Upload)
        ));
    }
}
