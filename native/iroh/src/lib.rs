//! The versioned wire contract shared by the companion and browser.

use iroh::{
    EndpointId, PublicKey, RelayUrl, Signature,
    endpoint::{ConnectError, ConnectingError, Connection, ConnectionError, TransportErrorCode},
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

#[cfg(target_family = "wasm")]
mod browser;
#[cfg(unix)]
pub mod mesh;
pub mod pairing;
#[cfg(all(test, not(target_family = "wasm")))]
mod property;
pub mod transport;
pub mod wire;

/// Prefer v3 framing. Keep v2 for peers that have not updated yet.
pub const ALPN: &[u8] = b"albedo/web/2";
pub const ALPN_ZSTD: &[u8] = b"albedo/web/3";

/// Negotiate once, before any proof, invitation or API request is sent.
///
/// # Errors
/// Returns the connection error, including a refusal of both versions.
pub async fn connect_peer(
    endpoint: &iroh::Endpoint,
    address: iroh::EndpointAddr,
) -> std::result::Result<Connection, ConnectError> {
    let opts = iroh::endpoint::ConnectOptions::new().with_additional_alpns(vec![ALPN.to_vec()]);
    Ok(endpoint
        .connect_with_opts(address, ALPN_ZSTD, opts)
        .await?
        .await?)
}

pub fn compressed(connection: &Connection) -> bool {
    connection.alpn() == ALPN_ZSTD
}

pub const MAX_HEADERS: usize = 32 * 1024;
pub const MAX_BODY: usize = 64 * 1024 * 1024;
pub const MAX_SOCKET_MESSAGE: usize = 1024 * 1024;
pub const CHUNK_SIZE: usize = 32 * 1024;

pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
pub type Headers = Vec<(String, String)>;

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct Hello {
    pub signer: PublicKey,
    pub purpose: Purpose,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Purpose {
    Connect,
    Pair {
        code: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        name: Option<String>,
    },
}

/// The one message a browser sends on the admission stream: who it is, what
/// it asks for, and its signature over both, bound to this connection.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct SignIn {
    pub hello: Hello,
    pub proof: Signature,
}

/// The domain label that starts every proof, and the label of the keying
/// material exported for it. It names the protocol version, so a proof made
/// for another version never verifies.
const PROOF_LABEL: &[u8] = b"albedo web v2 browser proof";
const PROOF_LABEL_ZSTD: &[u8] = b"albedo web v3 browser proof";

fn proof_label(connection: &Connection) -> &'static [u8] {
    if compressed(connection) {
        PROOF_LABEL_ZSTD
    } else {
        PROOF_LABEL
    }
}

/// The bytes a browser signs to prove its key on `connection`.
///
/// # Errors
///
/// Fails when the TLS session cannot export keying material.
pub fn proof_message(
    connection: &Connection,
    daemon: EndpointId,
    hello: &Hello,
) -> Result<Vec<u8>> {
    proof_transcript(
        proof_label(connection),
        daemon,
        &proof_binding(connection)?,
        hello,
    )
}

/// Keying material exported from the TLS session, so a proof cannot be
/// replayed on another connection. Both ends derive it from the TLS 1.3
/// exporter secret, which covers both ends' random values and key shares.
/// It needs a finished handshake, so a proof can never ride in early data.
fn proof_binding(connection: &Connection) -> Result<[u8; 32]> {
    let mut binding = [0u8; 32];
    connection
        .export_keying_material(&mut binding, proof_label(connection), b"")
        .map_err(|_| "could not bind browser proof to the TLS connection")?;
    Ok(binding)
}

fn proof_transcript(
    label: &[u8],
    daemon: EndpointId,
    binding: &[u8; 32],
    hello: &Hello,
) -> Result<Vec<u8>> {
    let mut message = label.to_vec();
    message.push(0);
    message.extend_from_slice(daemon.as_bytes());
    message.extend_from_slice(binding);
    serde_json::to_writer(&mut message, hello)?;
    Ok(message)
}

/// Checks a browser's sign-in on `connection`.
///
/// # Errors
///
/// Fails when the signature does not match or the proof cannot be built.
pub fn verify_proof(connection: &Connection, daemon: EndpointId, sign_in: &SignIn) -> Result<()> {
    verify_transcript(
        proof_label(connection),
        daemon,
        &proof_binding(connection)?,
        sign_in,
    )
}

/// Checks that `sign_in.hello.signer` signed the transcript of these inputs.
fn verify_transcript(
    label: &[u8],
    daemon: EndpointId,
    binding: &[u8; 32],
    sign_in: &SignIn,
) -> Result<()> {
    let message = proof_transcript(label, daemon, binding, &sign_in.hello)?;
    sign_in.hello.signer.verify(&message, &sign_in.proof)?;
    Ok(())
}

/// The TLS alert a server sends when it supports none of the offered ALPNs.
const NO_APPLICATION_PROTOCOL: u8 = 120;

/// Whether `error` is the companion refusing this build's [`ALPN`], which
/// means the page and the companion come from different builds.
pub fn protocol_refused(error: &ConnectError) -> bool {
    let closed = match error {
        ConnectError::Connecting {
            source: ConnectingError::ConnectionError { source, .. },
            ..
        }
        | ConnectError::Connection { source, .. } => source,
        _ => return false,
    };
    matches!(
        closed,
        ConnectionError::ConnectionClosed(close)
            if close.error_code == TransportErrorCode::crypto(NO_APPLICATION_PROTOCOL)
    )
}

/// The companion's answer on the admission stream.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Grant {
    Accepted,
    Denied,
    Unavailable,
    /// A pairing whose invitation another app has already redeemed.
    InvitationUsed,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct HttpRequest {
    pub method: String,
    pub path: String,
    pub headers: Headers,
    pub body_bytes: usize,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Request {
    Http(HttpRequest),
    Socket { path: String },
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
pub struct Response {
    pub status: u16,
    pub headers: Headers,
}

pub enum SocketKind {
    Text = 0,
    Binary = 1,
}

#[derive(Debug, PartialEq, Eq)]
pub enum SocketMessage {
    Text(String),
    Binary(Vec<u8>),
}

/// `value` as the relay `serve` registers with. A refusal names the relay,
/// since the daemon logs it when the companion cannot start: an
/// `ALBEDO_IROH_RELAY` the parser refuses otherwise shows only as pairing
/// never becoming ready.
///
/// # Errors
///
/// Fails for a value that is not an HTTPS origin.
pub fn parse_relay(value: &str) -> Result<RelayUrl> {
    let relay: RelayUrl = value
        .parse()
        .map_err(|error| format!("cannot use the relay {value:?}: {error}"))?;
    let url = &*relay;
    if url.scheme() != "https"
        || !url.has_host()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.path() != "/"
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(format!("cannot use the relay {value:?}: expected an HTTPS origin").into());
    }
    Ok(relay)
}

/// Whether a browser can open `value` as the web address of an invitation
/// link. `RelayUrl` parses with the `url` crate, which follows the WHATWG URL
/// standard and checks each `xn--` label as IDNA. Firefox checks those labels
/// too, while Chromium and WebKit skip the check, so this accepts only what all
/// three open. The daemon asks this through `albedo-iroh web` before it uses a
/// web address. Whether the address suits an invitation is the daemon's own
/// policy.
///
/// # Errors
///
/// Fails for a value the URL parser refuses.
pub fn check_web_address(value: &str) -> Result<()> {
    value
        .parse::<RelayUrl>()
        .map(|_| ())
        .map_err(|error| format!("cannot use the web address {value:?}: {error}").into())
}

/// `value` as the companion writes the relay it registers with, when
/// `parse_relay` accepts it.
///
/// # Errors
///
/// Fails when `parse_relay` refuses `value`.
pub fn canonical_relay(value: &str) -> Result<String> {
    Ok(parse_relay(value)?.to_string())
}

/// Writes `value` as one length-prefixed JSON frame.
///
/// # Errors
///
/// Fails for a frame over `MAX_HEADERS`, before writing anything, or when
/// the stream fails.
pub async fn write_json<T: Serialize>(
    stream: &mut (impl AsyncWrite + Unpin),
    value: &T,
) -> Result<()> {
    let bytes = serde_json::to_vec(value)?;
    stream
        .write_all(&frame_size(bytes.len(), MAX_HEADERS)?)
        .await?;
    stream.write_all(&bytes).await?;
    Ok(())
}

/// Reads one length-prefixed JSON frame.
///
/// # Errors
///
/// Fails for a missing, truncated, oversized, or malformed frame.
pub async fn read_json<T: DeserializeOwned>(stream: &mut (impl AsyncRead + Unpin)) -> Result<T> {
    let size = read_size(stream, MAX_HEADERS)
        .await?
        .ok_or("missing protocol message")?;
    let mut bytes = vec![0; size];
    stream.read_exact(&mut bytes).await?;
    Ok(serde_json::from_slice(&bytes)?)
}

/// Writes one length-prefixed socket message of `kind`.
///
/// # Errors
///
/// Fails for a message over `MAX_SOCKET_MESSAGE`, before writing anything, or
/// when the stream fails.
pub async fn write_socket_message(
    stream: &mut (impl AsyncWrite + Unpin),
    kind: SocketKind,
    bytes: &[u8],
    compressed: bool,
) -> Result<()> {
    if compressed {
        if bytes.len() > MAX_SOCKET_MESSAGE {
            return Err("message exceeds size limit".into());
        }
        stream.write_u8(kind as u8).await?;
        return wire::write_block(stream, bytes).await;
    }
    let mut prefix = [0; 5];
    prefix[..4].copy_from_slice(&frame_size(bytes.len() + 1, MAX_SOCKET_MESSAGE + 1)?);
    prefix[4] = kind as u8;
    stream.write_all(&prefix).await?;
    stream.write_all(bytes).await?;
    Ok(())
}

/// Reads one length-prefixed socket message, or `None` at the end of the
/// stream.
///
/// # Errors
///
/// Fails for a truncated, oversized, or malformed message.
pub async fn read_socket_message(
    stream: &mut (impl AsyncRead + Unpin),
    compressed: bool,
) -> Result<Option<SocketMessage>> {
    let mut kind = [0];
    let payload = if compressed {
        if stream.read(&mut kind).await? == 0 {
            return Ok(None);
        }
        wire::read_block(stream, MAX_SOCKET_MESSAGE)
            .await?
            .ok_or("missing socket payload")?
    } else {
        let Some(size) = read_size(stream, MAX_SOCKET_MESSAGE + 1).await? else {
            return Ok(None);
        };
        let size = size.checked_sub(1).ok_or("missing socket message kind")?;
        stream.read_exact(&mut kind).await?;
        let mut payload = vec![0; size];
        stream.read_exact(&mut payload).await?;
        payload
    };
    match kind[0] {
        0 => Ok(Some(SocketMessage::Text(String::from_utf8(payload)?))),
        1 => Ok(Some(SocketMessage::Binary(payload))),
        _ => Err("invalid socket message kind".into()),
    }
}

fn frame_size(size: usize, max: usize) -> Result<[u8; 4]> {
    if size > max {
        return Err("message exceeds size limit".into());
    }
    Ok(u32::try_from(size)?.to_be_bytes())
}

/// Reads a frame's length prefix. A stream that ends before the first byte has
/// no more frames; one that ends inside the prefix is truncated.
async fn read_size(stream: &mut (impl AsyncRead + Unpin), max: usize) -> Result<Option<usize>> {
    let mut size = [0; 4];
    let mut filled = 0;
    while filled < size.len() {
        match stream.read(&mut size[filled..]).await? {
            0 if filled == 0 => return Ok(None),
            0 => return Err("truncated message size".into()),
            count => filled += count,
        }
    }
    let size = u32::from_be_bytes(size) as usize;
    if size > max {
        return Err("message exceeds size limit".into());
    }
    Ok(Some(size))
}

#[cfg(all(test, not(target_family = "wasm")))]
mod tests {
    use super::*;
    use iroh::SecretKey;
    use proptest::prelude::*;
    use serde_json::Value;
    use std::time::Duration;
    use tokio::{io::duplex, time::timeout};

    /// Long enough for a correct read of in-memory data; a reader that waits
    /// for bytes that never come fails at this bound instead of hanging.
    const READ_BOUND: Duration = Duration::from_secs(2);

    fn block_on<F: std::future::Future>(future: F) -> F::Output {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(future)
    }

    #[derive(Clone, Debug, PartialEq, Eq)]
    struct ProofInputs {
        daemon: EndpointId,
        binding: [u8; 32],
        hello: Hello,
    }

    impl ProofInputs {
        fn transcript(&self) -> Vec<u8> {
            proof_transcript(PROOF_LABEL, self.daemon, &self.binding, &self.hello).unwrap()
        }

        fn verify(&self, proof: &Signature) -> bool {
            let sign_in = SignIn {
                hello: self.hello.clone(),
                proof: *proof,
            };
            verify_transcript(PROOF_LABEL, self.daemon, &self.binding, &sign_in).is_ok()
        }
    }

    #[derive(Clone, Debug)]
    struct ProofMutation {
        other_daemon: PublicKey,
        binding_at: usize,
        binding_bit: u8,
        other_signer: PublicKey,
        other_purpose: Purpose,
        code_suffix: String,
    }

    #[derive(Clone, Debug)]
    enum ByteEdit {
        FlipBit { index: usize, bit: u8 },
        Truncate(usize),
        Duplicate { start: usize, len: usize, at: usize },
        Delete { start: usize, len: usize },
        Insert { at: usize, byte: u8 },
    }

    impl ByteEdit {
        fn apply(&self, input: &mut Vec<u8>) {
            if input.is_empty() {
                if let Self::Insert { byte, .. } = *self {
                    input.push(byte);
                } else {
                    input.push(0);
                }
                return;
            }
            match *self {
                Self::FlipBit { index, bit } => {
                    let at = index % input.len();
                    input[at] ^= 1 << bit;
                }
                Self::Truncate(len) => input.truncate(len % input.len()),
                Self::Duplicate { start, len, at } => {
                    let start = start % input.len();
                    let end = start + (len % (input.len() - start)) + 1;
                    let copy = input[start..end].to_vec();
                    let at = at % (input.len() + 1);
                    input.splice(at..at, copy);
                }
                Self::Delete { start, len } => {
                    let start = start % input.len();
                    let end = start + (len % (input.len() - start)) + 1;
                    input.drain(start..end);
                }
                Self::Insert { at, byte } => {
                    let at = at % (input.len() + 1);
                    input.insert(at, byte);
                }
            }
        }
    }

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

    fn string_from(
        alphabet: &'static [u8],
        min: usize,
        max: usize,
    ) -> impl Strategy<Value = String> {
        prop::collection::vec(prop::sample::select(alphabet), min..=max)
            .prop_map(|bytes| String::from_utf8(bytes).expect("ASCII alphabet"))
    }

    fn secret_key() -> impl Strategy<Value = SecretKey> {
        any::<[u8; 32]>().prop_map(|bytes| SecretKey::from_bytes(&bytes))
    }

    fn purpose() -> impl Strategy<Value = Purpose> {
        prop_oneof![
            1 => Just(Purpose::Connect),
            2 => (text(12), prop::option::of(text(12)))
                .prop_map(|(code, name)| Purpose::Pair { code, name }),
        ]
    }

    fn proof_inputs() -> impl Strategy<Value = (SecretKey, ProofInputs)> {
        (secret_key(), secret_key(), any::<[u8; 32]>(), purpose()).prop_map(
            |(signer, daemon, binding, purpose)| {
                let inputs = ProofInputs {
                    daemon: daemon.public(),
                    binding,
                    hello: Hello {
                        signer: signer.public(),
                        purpose,
                    },
                };
                (signer, inputs)
            },
        )
    }

    fn proof_mutation() -> impl Strategy<Value = ProofMutation> {
        (
            secret_key(),
            0usize..32,
            0u8..8,
            secret_key(),
            purpose(),
            text(3),
        )
            .prop_map(
                |(
                    other_daemon,
                    binding_at,
                    binding_bit,
                    other_signer,
                    other_purpose,
                    code_suffix,
                )| {
                    ProofMutation {
                        other_daemon: other_daemon.public(),
                        binding_at,
                        binding_bit: 1 << binding_bit,
                        other_signer: other_signer.public(),
                        other_purpose,
                        code_suffix,
                    }
                },
            )
    }

    /// Every way to change exactly one input.
    fn single_changes(
        mutation: &ProofMutation,
        inputs: &ProofInputs,
    ) -> Vec<(&'static str, ProofInputs)> {
        let mut changes = Vec::new();
        let mut change = |label, edit: &mut dyn FnMut(&mut ProofInputs)| {
            let mut changed = inputs.clone();
            edit(&mut changed);
            if changed != *inputs {
                changes.push((label, changed));
            }
        };
        change("daemon", &mut |i| i.daemon = mutation.other_daemon);
        change("binding byte", &mut |i| {
            i.binding[mutation.binding_at] ^= mutation.binding_bit;
        });
        change("daemon and binding swapped", &mut |i| {
            let daemon = *i.daemon.as_bytes();
            if let Ok(binding) = PublicKey::from_bytes(&i.binding) {
                i.daemon = binding;
                i.binding = daemon;
            }
        });
        change("signer", &mut |i| i.hello.signer = mutation.other_signer);
        change("purpose", &mut |i| {
            i.hello.purpose = mutation.other_purpose.clone();
        });
        change("purpose kind", &mut |i| {
            i.hello.purpose = match &i.hello.purpose {
                Purpose::Connect => Purpose::Pair {
                    code: String::new(),
                    name: None,
                },
                Purpose::Pair { .. } => Purpose::Connect,
            }
        });
        change("code", &mut |i| {
            if let Purpose::Pair { code, .. } = &mut i.hello.purpose {
                code.push('x');
                code.push_str(&mutation.code_suffix);
            }
        });
        change("name", &mut |i| {
            if let Purpose::Pair { name, .. } = &mut i.hello.purpose {
                *name = match name.take() {
                    None => Some(String::new()),
                    Some(_) => None,
                };
            }
        });
        changes
    }

    /// The proof text of protocol version 1, which signed a challenge from the
    /// companion between the daemon's endpoint ID and the binding.
    fn version_1_transcript(inputs: &ProofInputs, challenge: &[u8; 32]) -> Vec<u8> {
        let mut message = b"albedo web v1 browser proof\0".to_vec();
        message.extend_from_slice(inputs.daemon.as_bytes());
        message.extend_from_slice(challenge);
        message.extend_from_slice(&inputs.binding);
        serde_json::to_writer(&mut message, &inputs.hello).unwrap();
        message
    }

    /// Pairs of hellos whose text fields hold the same characters with the
    /// boundary between them moved, or with one field's syntax inside another.
    fn boundary_hellos(joined: &str, signer: PublicKey) -> Vec<Hello> {
        let pair = |code: &str, name: Option<&str>| Hello {
            signer,
            purpose: Purpose::Pair {
                code: code.to_owned(),
                name: name.map(str::to_owned),
            },
        };
        let chars: Vec<char> = joined.chars().collect();
        let mut hellos = vec![
            Hello {
                signer,
                purpose: Purpose::Connect,
            },
            pair("", None),
            pair("", Some("")),
            pair(joined, None),
            pair(joined, Some("")),
            pair(r#"a","name":"b"#, None),
            pair("a", Some("b")),
            pair(r#"a"},"x":{"kind":"connect"#, None),
        ];
        for split in 0..=chars.len() {
            let code: String = chars[..split].iter().collect();
            let name: String = chars[split..].iter().collect();
            hellos.push(pair(&code, Some(&name)));
        }
        hellos
    }

    fn request() -> impl Strategy<Value = Request> {
        prop_oneof![
            1 => text(40).prop_map(|path| Request::Socket { path }),
            3 => (
                text(8),
                text(60),
                prop::collection::vec((text(10), text(30)), 0..6),
                any::<usize>(),
                0u32..64,
            )
                .prop_map(|(method, path, headers, raw_len, shift)| {
                    Request::Http(HttpRequest {
                        method,
                        path,
                        headers,
                        body_bytes: raw_len >> shift,
                    })
                }),
        ]
    }

    fn socket_message() -> impl Strategy<Value = SocketMessage> {
        prop_oneof![
            text(40).prop_map(SocketMessage::Text),
            prop::collection::vec(any::<u8>(), 0..200).prop_map(SocketMessage::Binary),
        ]
    }

    fn byte_edit() -> impl Strategy<Value = ByteEdit> {
        prop_oneof![
            (any::<usize>(), 0u8..8).prop_map(|(index, bit)| ByteEdit::FlipBit { index, bit }),
            any::<usize>().prop_map(ByteEdit::Truncate),
            (any::<usize>(), any::<usize>(), any::<usize>())
                .prop_map(|(start, len, at)| ByteEdit::Duplicate { start, len, at }),
            (any::<usize>(), any::<usize>())
                .prop_map(|(start, len)| ByteEdit::Delete { start, len }),
            (any::<usize>(), any::<u8>()).prop_map(|(at, byte)| ByteEdit::Insert { at, byte }),
        ]
    }

    #[derive(Clone, Debug)]
    enum StreamSeed {
        Raw(Vec<u8>),
        MutatedJson { request: Request, edit: ByteEdit },
        Prefixed { size: u32, tail: Vec<u8> },
    }

    fn stream_seed() -> impl Strategy<Value = (StreamSeed, Option<usize>)> {
        let seed = prop_oneof![
            prop::collection::vec(any::<u8>(), 0..64).prop_map(StreamSeed::Raw),
            (request(), byte_edit())
                .prop_map(|(request, edit)| StreamSeed::MutatedJson { request, edit }),
            (0u32..48, prop::collection::vec(any::<u8>(), 0..64))
                .prop_map(|(size, tail)| StreamSeed::Prefixed { size, tail }),
        ];
        let truncate = prop_oneof![
            3 => Just(None),
            1 => any::<usize>().prop_map(Some),
        ];
        (seed, truncate)
    }

    async fn encode_json<T: Serialize>(value: &T) -> Result<Vec<u8>> {
        let mut bytes = Vec::new();
        write_json(&mut bytes, value).await?;
        Ok(bytes)
    }

    /// Feeds only a length prefix and keeps the stream open, so a reader that
    /// waits for the body instead of checking the prefix runs into the bound.
    async fn refuses_prefix<T>(
        size: u32,
        read: impl AsyncFnOnce(&mut tokio::io::DuplexStream) -> Result<T>,
    ) {
        let (mut writer, mut reader) = duplex(64);
        writer.write_all(&size.to_be_bytes()).await.unwrap();
        let result = timeout(READ_BOUND, read(&mut reader))
            .await
            .unwrap_or_else(|_| panic!("waited for the body of a {size}-byte frame"));
        assert!(result.is_err(), "{size}");
        drop(writer);
    }

    /// A URL-like string from a grammar that mostly produces near-valid relays.
    fn relay_candidate() -> impl Strategy<Value = String> {
        let scheme = prop::sample::select(&[
            "https://",
            "https://",
            "https://",
            "HTTPS://",
            "http://",
            "wss://",
            "https:",
            "https:/",
            "https:///",
            "",
            "ftp://",
            " https://",
        ]);
        let userinfo = prop_oneof![
            7 => Just(""),
            1 => prop::sample::select(&["user@", ":pw@", "user:pw@", "@", "%40@"]),
        ];
        let label = prop_oneof![
            1 => (0u16..=999).prop_map(|n| n.to_string()),
            2 => string_from(b"abcxyz019-", 1, 8),
        ];
        let host = prop_oneof![
            1 => prop::collection::vec(label, 1..=4).prop_map(|labels| labels.join(".")),
            1 => prop::collection::vec(0u16..=300, 4..=4)
                .prop_map(|octets| octets.iter().map(ToString::to_string).collect::<Vec<_>>().join(".")),
            1 => any::<u32>().prop_map(|n| format!("0x{n:x}")),
            1 => prop::sample::select(&[
                "[::1]",
                "[2001:db8::1]",
                "[::ffff:10.0.0.1]",
                "[fe80::1%25eth0]",
                "[::1",
                "::1",
                "[]",
                "[v1.x]",
            ])
            .prop_map(str::to_owned),
            1 => prop::sample::select(&[
                "relay.example",
                "RELAY.Example.",
                "xn--caf-dma.example",
                "café.example",
                "re lay.example",
                "re\tlay.example",
                "relay..example",
                "",
                "localhost",
                "%72elay.example",
            ])
            .prop_map(str::to_owned),
            1 => text(10),
            2 => Just("relay.example".to_owned()),
        ];
        let port = prop_oneof![
            1 => (0u32..=70000).prop_map(|p| format!(":{p}")),
            1 => Just(":".to_owned()),
            1 => prop::sample::select(&[":443", ":0443", ":+1", ":-1", ": 1", ":1a"])
                .prop_map(str::to_owned),
            1 => Just(String::new()),
        ];
        let path = prop_oneof![
            2 => prop::sample::select(&[
                "/a", "/.", "/..", "/%2e", "/./", "//", "/a/..", "\\", "/ ", "/é",
            ])
            .prop_map(str::to_owned),
            3 => Just("/".to_owned()),
            3 => Just(String::new()),
        ];
        let query = prop_oneof![
            7 => Just(""),
            1 => prop::sample::select(&["?", "?a=1", "?#"]),
        ];
        let fragment = prop_oneof![
            7 => Just(""),
            1 => prop::sample::select(&["#", "#a"]),
        ];
        let space = prop_oneof![
            9 => Just(""),
            1 => prop::sample::select(&[" ", "\t", "\n", "\u{a0}"]),
        ];
        (scheme, userinfo, host, port, path, query, fragment, space).prop_map(
            |(scheme, userinfo, host, port, path, query, fragment, space)| {
                format!("{scheme}{userinfo}{host}{port}{path}{query}{fragment}{space}")
            },
        )
    }

    fn valid_relay_origin() -> impl Strategy<Value = String> {
        let scheme = prop::sample::select(&["https://", "HTTPS://"]);
        let label = string_from(b"abcxyz019", 1, 8);
        let domain = (
            prop::collection::vec(label, 1..=3),
            string_from(b"abcxyz", 2, 6),
        )
            .prop_map(|(mut labels, tld)| {
                labels.push(tld);
                labels.join(".")
            });
        let ipv4 = (any::<u8>(), any::<u8>(), any::<u8>(), any::<u8>())
            .prop_map(|(a, b, c, d)| format!("{a}.{b}.{c}.{d}"));
        let named = prop::sample::select(&[
            "[::1]",
            "[2001:db8::1]",
            "[::ffff:10.0.0.1]",
            "relay.example",
            "RELAY.Example.",
            "xn--caf-dma.example",
            "café.example",
            "localhost",
        ])
        .prop_map(str::to_owned);
        let host = prop_oneof![domain, ipv4, named];
        let port = prop_oneof![
            Just(String::new()),
            Just(":443".to_owned()),
            (1u16..=65535).prop_map(|p| format!(":{p}")),
        ];
        let path = prop::sample::select(&["", "/"]);
        (scheme, host, port, path)
            .prop_map(|(scheme, host, port, path)| format!("{scheme}{host}{port}{path}"))
    }

    fn assert_relay_origin_and_fixed_point(
        input: &str,
        relay: &RelayUrl,
    ) -> std::result::Result<(), TestCaseError> {
        let url = &**relay;
        prop_assert_eq!(url.scheme(), "https", "{:?}", input);
        prop_assert!(url.has_host() && url.host_str().is_some_and(|h| !h.is_empty()));
        prop_assert!(
            url.username().is_empty() && url.password().is_none(),
            "{input:?}"
        );
        prop_assert_eq!(url.path(), "/", "{:?}", input);
        prop_assert!(
            url.query().is_none() && url.fragment().is_none(),
            "{input:?}"
        );
        let again = parse_relay(&relay.to_string())
            .unwrap_or_else(|error| panic!("{input:?} -> {relay}: {error}"));
        prop_assert_eq!(&again, relay, "{:?}", input);
        prop_assert_eq!(again.to_string(), relay.to_string(), "{:?}", input);
        Ok(())
    }

    proptest! {
        #![proptest_config(crate::property::config(40))]

        #[test]
        fn a_proof_verifies_only_for_the_inputs_it_signed(
            (signer, inputs) in proof_inputs(),
            mutation in proof_mutation(),
            forger in secret_key(),
        ) {
            prop_assume!(forger.public() != signer.public());
            let signature = signer.sign(&inputs.transcript());
            prop_assert!(inputs.verify(&signature), "{inputs:?}");
            for (label, changed) in single_changes(&mutation, &inputs) {
                prop_assert!(!changed.verify(&signature), "{label}: {changed:?}");
            }
            // Another key's signature over the same transcript.
            let forged = forger.sign(&inputs.transcript());
            prop_assert!(!inputs.verify(&forged), "{inputs:?}");
        }

        #[test]
        fn a_version_1_proof_never_verifies(
            (signer, inputs) in proof_inputs(),
            random_challenge in any::<[u8; 32]>(),
        ) {
            // Also the challenge a version 2 binding would line up with.
            for challenge in [random_challenge, inputs.binding] {
                let old = signer.sign(&version_1_transcript(&inputs, &challenge));
                prop_assert!(!inputs.verify(&old), "{inputs:?}");
            }
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(100))]

        #[test]
        fn distinct_inputs_never_share_a_transcript(
            (_, base) in proof_inputs(),
            mutation in proof_mutation(),
            part_a in text(6),
            part_b in text(6),
        ) {
            let mut all = vec![base.clone()];
            all.extend(single_changes(&mutation, &base).into_iter().map(|(_, i)| i));
            let joined = format!("{part_a}{part_b}");
            for hello in boundary_hellos(&joined, base.hello.signer) {
                all.push(ProofInputs {
                    hello,
                    ..base.clone()
                });
            }
            // Bytes moved between the fixed-width fields.
            let mut shifted = base.clone();
            shifted.binding.rotate_right(1);
            all.push(shifted);
            for (i, a) in all.iter().enumerate() {
                for b in &all[i + 1..] {
                    if a != b {
                        prop_assert_ne!(a.transcript(), b.transcript(), "{:?}\n{:?}", a, b);
                    }
                }
            }
        }

        #[test]
        fn truncated_frames_are_errors(
            req in request(),
            payload in text(30),
        ) {
            block_on(async {
                let json = encode_json(&req).await.unwrap();
                let mut socket = Vec::new();
                write_socket_message(&mut socket, SocketKind::Text, payload.as_bytes(), false)
                    .await
                    .unwrap();
                for cut in 1..json.len() {
                    let (mut writer, mut reader) = duplex(json.len());
                    writer.write_all(&json[..cut]).await.unwrap();
                    drop(writer);
                    let result = timeout(READ_BOUND, read_json::<Request>(&mut reader)).await;
                    assert!(result.expect("hung").is_err(), "cut at {cut}");
                }
                for cut in 1..socket.len() {
                    let (mut writer, mut reader) = duplex(socket.len());
                    writer.write_all(&socket[..cut]).await.unwrap();
                    drop(writer);
                    let result = timeout(READ_BOUND, read_socket_message(&mut reader, false)).await;
                    assert!(result.expect("hung").is_err(), "cut at {cut}");
                }
            });
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(500))]

        #[test]
        fn json_frames_round_trip(
            values in prop::collection::vec(request(), 1..=4),
        ) {
            block_on(async {
                let mut stream = Vec::new();
                for value in &values {
                    stream.extend(encode_json(value).await.unwrap());
                }
                let mut reader = stream.as_slice();
                for value in &values {
                    assert_eq!(read_json::<Request>(&mut reader).await.unwrap(), *value);
                }
                assert_eq!(reader, b"");
            });
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(50))]

        #[test]
        fn oversized_prefixes_are_refused_before_the_body(
            json_size in (MAX_HEADERS as u32 + 1)..=u32::MAX,
            socket_size in (MAX_SOCKET_MESSAGE as u32 + 2)..=u32::MAX,
        ) {
            block_on(async {
                refuses_prefix(json_size, async |r| read_json::<Value>(r).await).await;
                refuses_prefix(socket_size, async |r| read_socket_message(r, false).await).await;
            });
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(300))]

        #[test]
        fn socket_messages_round_trip(
            messages in prop::collection::vec(socket_message(), 0..=4),
        ) {
            block_on(async {
                let mut stream = Vec::new();
                for message in &messages {
                    let (kind, bytes) = match message {
                        SocketMessage::Text(text) => (SocketKind::Text, text.as_bytes()),
                        SocketMessage::Binary(bytes) => (SocketKind::Binary, bytes.as_slice()),
                    };
                    write_socket_message(&mut stream, kind, bytes, false)
                        .await
                        .unwrap();
                }
                let mut reader = stream.as_slice();
                for message in &messages {
                    assert_eq!(
                        read_socket_message(&mut reader, false).await.unwrap().as_ref(),
                        Some(message)
                    );
                }
                assert_eq!(read_socket_message(&mut reader, false).await.unwrap(), None);
            });
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(2000))]

        #[test]
        fn random_streams_never_panic_or_exceed_the_limits(
            (seed, truncate) in stream_seed(),
        ) {
            block_on(async {
                let mut stream = match seed {
                    StreamSeed::Raw(bytes) => bytes,
                    StreamSeed::MutatedJson { request, edit } => {
                        let mut frame = encode_json(&request).await.unwrap();
                        edit.apply(&mut frame);
                        frame
                    }
                    StreamSeed::Prefixed { size, tail } => {
                        let mut frame = size.to_be_bytes().to_vec();
                        frame.extend(tail);
                        frame
                    }
                };
                if let Some(len) = truncate {
                    stream.truncate(len % (stream.len() + 1));
                }
                let declared = stream
                    .get(..4)
                    .map(|prefix| u32::from_be_bytes(prefix.try_into().unwrap()) as usize);
                let mut reader = stream.as_slice();
                if let Ok(value) = read_json::<Value>(&mut reader).await {
                    let declared = declared.unwrap();
                    assert!(declared <= MAX_HEADERS);
                    assert_eq!(stream.len() - reader.len(), 4 + declared);
                    assert_eq!(
                        serde_json::from_slice::<Value>(&stream[4..4 + declared]).unwrap(),
                        value
                    );
                }
                let mut reader = stream.as_slice();
                match read_socket_message(&mut reader, false).await {
                    Ok(Some(message)) => {
                        let declared = declared.unwrap();
                        assert!((1..=MAX_SOCKET_MESSAGE + 1).contains(&declared));
                        assert_eq!(stream.len() - reader.len(), 4 + declared);
                        let payload = &stream[5..4 + declared];
                        match message {
                            SocketMessage::Text(text) => {
                                assert_eq!(stream[4], 0);
                                assert_eq!(text.as_bytes(), payload);
                            }
                            SocketMessage::Binary(bytes) => {
                                assert_eq!(stream[4], 1);
                                assert_eq!(bytes, payload);
                            }
                        }
                    }
                    Ok(None) => assert_eq!(stream, b""),
                    Err(_) => (),
                }
            });
        }

        #[test]
        fn accepted_relays_are_https_origins_and_fixed_points(
            input in relay_candidate(),
        ) {
            let Ok(relay) = parse_relay(&input) else {
                return Ok(());
            };
            assert_relay_origin_and_fixed_point(&input, &relay)?;
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(500))]

        #[test]
        fn valid_https_origins_parse_as_fixed_points(
            input in valid_relay_origin(),
        ) {
            let relay = parse_relay(&input)
                .unwrap_or_else(|error| panic!("{input:?}: {error}"));
            assert_relay_origin_and_fixed_point(&input, &relay)?;
        }
    }

    #[tokio::test]
    async fn json_frames_stop_at_the_size_limit() {
        // A JSON string of `size` bytes, quotes included.
        let string_of = |size: usize| "a".repeat(size - 2);
        let at_limit = encode_json(&string_of(MAX_HEADERS)).await.unwrap();
        assert_eq!(
            read_json::<String>(&mut at_limit.as_slice()).await.unwrap(),
            string_of(MAX_HEADERS)
        );
        // The writer refuses before writing anything.
        let mut written = Vec::new();
        assert!(
            write_json(&mut written, &string_of(MAX_HEADERS + 1))
                .await
                .is_err()
        );
        assert_eq!(written, b"");
    }

    #[tokio::test]
    async fn oversized_boundary_prefixes_are_refused_before_the_body() {
        for size in [MAX_HEADERS as u32 + 1, u32::MAX] {
            refuses_prefix(size, async |r| read_json::<Value>(r).await).await;
        }
        for size in [MAX_SOCKET_MESSAGE as u32 + 2, u32::MAX] {
            refuses_prefix(size, async |r| read_socket_message(r, false).await).await;
        }
    }

    #[tokio::test]
    async fn empty_streams_match_frame_expectations() {
        // An empty stream has no frame, which only the socket reader accepts.
        assert!(read_json::<Value>(&mut [].as_slice()).await.is_err());
        assert_eq!(
            read_socket_message(&mut [].as_slice(), false)
                .await
                .unwrap(),
            None
        );
    }

    #[tokio::test]
    async fn socket_messages_stop_at_the_size_limit() {
        for compressed in [false, true] {
            socket_limits(compressed).await;
        }
        for bytes in [
            vec![0],
            vec![1, 0, 0],
            vec![2, 0, 0, 0, 0],
            vec![0, 0, 0, 0, 1, 255],
        ] {
            assert!(
                read_socket_message(&mut bytes.as_slice(), true)
                    .await
                    .is_err()
            );
        }
    }

    async fn socket_limits(compressed: bool) {
        let messages = [
            SocketMessage::Binary(Vec::new()),
            SocketMessage::Binary(vec![7; MAX_SOCKET_MESSAGE]),
            SocketMessage::Text("é".repeat(MAX_SOCKET_MESSAGE / 2)),
        ];
        let mut stream = Vec::new();
        for message in &messages {
            let (kind, bytes) = match message {
                SocketMessage::Text(text) => (SocketKind::Text, text.as_bytes()),
                SocketMessage::Binary(bytes) => (SocketKind::Binary, bytes.as_slice()),
            };
            write_socket_message(&mut stream, kind, bytes, compressed)
                .await
                .unwrap();
        }
        if compressed {
            assert!(stream.len() < MAX_SOCKET_MESSAGE);
        }
        let mut reader = stream.as_slice();
        for message in &messages {
            assert_eq!(
                read_socket_message(&mut reader, compressed)
                    .await
                    .unwrap()
                    .as_ref(),
                Some(message)
            );
        }
        assert_eq!(
            read_socket_message(&mut reader, compressed).await.unwrap(),
            None
        );

        let mut written = Vec::new();
        let over = vec![0; MAX_SOCKET_MESSAGE + 1];
        assert!(
            write_socket_message(&mut written, SocketKind::Binary, &over, compressed)
                .await
                .is_err()
        );
        assert_eq!(written, b"");
    }
}
