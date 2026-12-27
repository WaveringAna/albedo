//// A streaming HTTP/1.1 client over a socket the calling process owns,
//// plain for http and verified TLS for https. Each streamed packet wakes
//// only the caller, and a finished exchange leaves its connection with
//// `pool` for the next request to the same host.
////
//// `open` takes `Options`: the `route` the connection takes, direct or
//// through a proxy (`albedo_http/route`), the roots an HTTPS server must
//// chain to (`albedo_http/tls`), and an optional admission check. The
//// client reads no settings, environment or process context of its own. A
//// body is iodata that may carry deferred and digest parts and ask for
//// compression; `albedo_http/body` owns its rules.
////
//// A connection's state lives in its owner's process dictionary, so `close`
//// sees how far the last receive read and can tell a reusable connection
//// from a broken one. The socket closes when its owner exits. The
//// per-socket receive is native, in `albedo_http_ffi.erl`.

import albedo_bytes/text
import albedo_clock
import albedo_env
import albedo_http/address.{type Address}
import albedo_http/body as request_body
import albedo_http/connect.{type Transport, Tcp, Tls}
import albedo_http/framing.{type Framing}
import albedo_http/internal/otp
import albedo_http/pool
import albedo_http/route.{type Route}
import albedo_http/socket.{type Socket}
import albedo_http/tls.{type Trust}
import albedo_http/wire
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process.{type Pid}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// A streaming HTTP connection owned by the process that opened it.
pub opaque type Connection {
  AlbedoHttp(owner: Pid, ref: Reference)
}

pub type Error {
  InvalidUrl
  /// Caller-supplied header names or values are invalid; nothing was sent.
  InvalidHeaders
  TransportError(String)
  /// The trusted host's pre-write admission check refused this request.
  RequestRefused(String)
  TimedOut
}

pub type Message {
  Headers(status: Int, headers: List(#(String, String)), final: Bool)
  Data(bytes: BitArray, final: Bool)
}

/// How a request reaches its server and what it must pass before it is sent.
pub type Options {
  Options(
    /// Direct, or through a proxy. A kept connection is reused only for a
    /// request on the same route.
    route: Route,
    /// The roots an HTTPS server's certificate must chain to. A kept
    /// connection is reused only for a request that trusts the same roots.
    trust: Trust,
    /// A check on where a new connection would go, run before it is made.
    /// On a direct or socks5 route it is told each address the host resolves
    /// to, and only the addresses it admits are dialed; before a proxy that
    /// resolves the host itself it is told `Proxied`. A refused request makes
    /// no connection. A request with one never takes a kept connection, and
    /// `guard` still checks the socket it gets.
    admit: Option(fn(Peer) -> Result(Nil, String)),
    /// An admission check run on the connected socket immediately before
    /// the request's first byte, told where the socket goes. An error
    /// refuses the request with its message, which must be safe to show; a
    /// check that raises refuses it with a constant message. A guarded
    /// request may take a kept connection but is never sent twice.
    guard: Option(fn(Peer) -> Result(Nil, String)),
  )
}

/// Where a connection goes, as its admission checks see it.
pub type Peer {
  /// The address a direct connection is connected to, or the one a socks5
  /// proxy is asked for, which albedo resolves.
  Reached(Address)
  /// An HTTP or socks5h proxy, which resolves and reaches the host itself.
  Proxied
}

/// A direct connection that trusts OTP's store, with no admission check.
pub fn options() -> Options {
  Options(route: route.Direct, trust: tls.SystemRoots, admit: None, guard: None)
}

// Socket messages that may queue before the socket pauses; the client
// re-arms on the passive message instead of once per packet.
const active_count = 16

const no_local_socket =
  "connection failed: this machine could not open a local socket (EADDRNOTAVAIL or EINVAL); its ephemeral ports may be exhausted by another program's connections"

type Guard =
  fn(Peer) -> Result(Nil, String)

type Request {
  Request(
    transport: Transport,
    host: String,
    port: Int,
    target: String,
    method: String,
    admit: Option(Guard),
    guard: Option(Guard),
    route: Route,
    trust: Trust,
    /// The address a socks5 proxy was asked for, when albedo resolved it.
    reached: Option(Address),
  )
}

// `retry` holds what a pooled connection needs to send its request again
// while nothing has come back. `body_wait` bounds a body read, and
// `receive_deadline` every read, for the current receive call only. A
// connection `open_fresh` made is not `poolable`.
type State {
  State(
    socket: Socket,
    transport: Transport,
    key: pool.Key,
    timeout: Int,
    phase: Phase,
    reusable: Bool,
    poolable: Bool,
    guard: Option(Guard),
    retry: Option(Retry),
    body_wait: Option(Int),
    receive_deadline: Option(Int),
  )
}

type Phase {
  ReadingHead(buffer: BitArray)
  ReadingBody(frame: Framing, buffer: BitArray)
  Failed
}

type Retry {
  Retry(request: Request, headers: List(#(String, String)), body: StringTree)
}

// What a close means while a read waits for more bytes.
type OnClose {
  EndsBody
  ClosedEarly
}

type SendFailure {
  Refused(String)
  SendFailed(String)
}

// How the native writer reports a failed body write.
type Head {
  Head(
    version: #(Int, Int),
    status: Int,
    headers: List(#(String, String)),
    rest: BitArray,
  )
  More
  HeadError(reason: Dynamic)
}

// The body form the native writer sends.
// The process-dictionary key of a connection's state, which compiles to
// `{albedo_http_state, Ref}`.
type StateKey {
  AlbedoHttpState(ref: Reference)
}

type SslNotStarted {
  SslNotStarted(reason: Dynamic)
}

type Undefined {
  Undefined
}

type SocketOption {
  Binary
  Active(Bool)
  Packet(otp.PacketMode)
  Nodelay(Bool)
  SendTimeout(Int)
  SendTimeoutClose(Bool)
  Keepalive(Bool)
  Raw(protocol: Int, option: Int, value: BitArray)
}

type TlsOption {
  Verify(otp.Verification)
  Cacerts(List(Dynamic))
  CustomizeHostnameCheck(List(HostnameCheck))
  AlpnAdvertisedProtocols(List(BitArray))
  ServerNameIndication(Charlist)
}

type HostnameCheck {
  MatchFun(Dynamic)
}

/// Open a POST request and begin its streaming response.
/// Header names must be nonempty HTTP tokens and values must contain no CR/LF.
/// Invalid headers are refused before socket acquisition. Valid values retain
/// their exact bytes, including caller-supplied signed Host headers.
pub fn open(
  options: Options,
  url: String,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
) -> Result(Connection, Error) {
  open_method(options, "POST", url, headers, body, timeout_ms)
}

/// `open` with another HTTP method; a GET sends no body.
pub fn open_method(
  options: Options,
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
) -> Result(Connection, Error) {
  use <- valid_request(headers, timeout_ms)
  use connection <- result.map(
    opened(parse_url(url, method, options), fn(request) {
      let #(headers, body) = encode_body(headers, body)
      connection(request, headers, body, timeout_ms)
    }),
  )
  // Encoding the request left garbage the caller may sit on for the whole
  // response; drop it before waiting.
  garbage_collect()
  connection
}

/// `open_method` on a connection of its own, made for this request and
/// closed after it: it is never taken from or given back to the pool, and
/// the request, which says `Connection: close`, is never sent twice.
pub fn open_fresh(
  options: Options,
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
) -> Result(Connection, Error) {
  use <- valid_request(headers, timeout_ms)
  use request <- opened(parse_url(url, method, options))
  let #(headers, body) =
    encode_body([#("connection", "close"), ..headers], body)
  use state <- result.map(fresh(request, headers, body, timeout_ms))
  State(..state, poolable: False)
}

/// `open` on a fresh connection that is never pooled or replayed, for a
/// side-effecting request. The socket still belongs to the caller.
pub fn open_once(
  options: Options,
  url: String,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
) -> Result(Connection, Error) {
  open_once_with_timeouts(
    options,
    url,
    headers,
    body,
    connect_ms: timeout_ms,
    header_ms: timeout_ms,
  )
}

/// Open a fresh POST with separate budgets for connecting and waiting for
/// response headers. An absolute response deadline can still bound the full
/// exchange via `receive_until`.
pub fn open_once_with_timeouts(
  options: Options,
  url: String,
  headers: List(#(String, String)),
  body: StringTree,
  connect_ms connect_ms: Int,
  header_ms header_ms: Int,
) -> Result(Connection, Error) {
  use <- valid_request(headers, int.min(connect_ms, header_ms))
  use request <- opened(parse_url(url, "POST", options))
  let #(headers, body) = encode_body(headers, body)
  use state <- result.map(fresh(request, headers, body, connect_ms))
  State(..state, timeout: header_ms)
}

/// A connection the calling process owns, its state made by `start`, or
/// `InvalidUrl` for a URL that did not parse.
fn opened(
  request: Result(Request, Nil),
  start: fn(Request) -> Result(State, Error),
) -> Result(Connection, Error) {
  use request <- result.try(result.replace_error(request, InvalidUrl))
  use state <- result.map(start(request))
  let ref = reference.new()
  store(ref, state)
  AlbedoHttp(process.self(), ref)
}

// Validates before pool checkout or connect, without rewriting signed bytes.
fn valid_request(
  headers: List(#(String, String)),
  timeout_ms: Int,
  next: fn() -> Result(Connection, Error),
) -> Result(Connection, Error) {
  case timeout_ms > 0, list.all(headers, valid_header) {
    False, _ -> Error(InvalidUrl)
    True, False -> Error(InvalidHeaders)
    True, True -> next()
  }
}

// Erlang callers can pass any term, so the shape is checked first.
fn valid_header(header: #(String, String)) -> Bool {
  let entry: Dynamic = coerce(header)
  is_tuple(entry)
  && tuple_size(entry) == 2
  && is_binary(element(1, entry))
  && is_binary(element(2, entry))
  && {
    let #(name, value) = header
    is_field_name(name) && !has_bytes(value, "\r") && !has_bytes(value, "\n")
  }
}

/// Whether `name` is a nonempty RFC 9110 HTTP field-name token.
pub fn is_field_name(name: String) -> Bool {
  wire.is_field_name(name)
}

// A body `request_body.zstd` or `gzip` wrapped goes out compressed, under
// its content encoding.
fn encode_body(
  headers: List(#(String, String)),
  body: StringTree,
) -> #(List(#(String, String)), StringTree) {
  case request_body.encode(body) {
    #(Some(encoding), body) -> #(
      [#("content-encoding", encoding), ..headers],
      body,
    )
    #(None, body) -> #(headers, body)
  }
}

// A pooled connection first. One the server closed while it sat idle fails
// its send or closes before answering; an unguarded request goes out again
// on a new connection (see `closed`). Guarded requests never replay
// implicitly. A request checked before it connects, or a guarded one
// through socks5, whose checks need the address albedo resolved, always
// connects anew.
fn connection(
  request: Request,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
) -> Result(State, Error) {
  let kept = case request.admit, request.guard, request.route {
    Some(_), _, _ | _, Some(_), route.Proxy(route.Socks5, ..) -> Error(Nil)
    _, _, _ -> pool.checkout(key(request))
  }
  case kept {
    Ok(pooled) ->
      case start(request, pooled, headers, body, timeout_ms, True) {
        Ok(state) -> Ok(state)
        Error(error) ->
          case request.guard {
            None -> fresh(request, headers, body, timeout_ms)
            Some(_) -> Error(error)
          }
      }
    Error(Nil) -> fresh(request, headers, body, timeout_ms)
  }
}

fn fresh(
  request: Request,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
) -> Result(State, Error) {
  let deadline = albedo_clock.monotonic_ms() + timeout_ms
  use #(request, pinned) <- result.try(admitted(request, timeout_ms))
  let left = int.max(1, deadline - albedo_clock.monotonic_ms())
  case connect_socket(request, pinned, left) {
    Ok(connected) -> start(request, connected, headers, body, timeout_ms, False)
    Error(reason) ->
      case atom_named(reason) {
        Ok("timeout") -> Error(TimedOut)
        Ok("einval") | Ok("eaddrnotavail") ->
          Error(TransportError(no_local_socket))
        _ -> Error(TransportError(failure("connection failed", reason)))
      }
  }
}

// Where a new connection may go. A direct request with `admit`, or a socks5
// one with either check, resolves the host here: the addresses `admit`
// allows are the only ones dialed, and socks5 asks its proxy for the first,
// which its checks are then told. A proxy that resolves the host itself is
// only asked whether it may be used.
fn admitted(
  request: Request,
  timeout_ms: Int,
) -> Result(#(Request, List(Address)), Error) {
  use <- bool.lazy_guard(when: !resolves(request), return: fn() {
    verdict(request.admit, Proxied)
    |> result.map_error(RequestRefused)
    |> result.replace(#(request, []))
  })
  let found = address.resolve(request.host, timeout_ms)
  use <- bool.lazy_guard(when: found == [], return: fn() {
    Error(TransportError(failure("connection failed", nxdomain())))
  })
  let verdicts =
    list.map(found, fn(found) {
      #(found, verdict(request.admit, Reached(found)))
    })
  let pinned =
    list.filter_map(verdicts, fn(verdict) {
      result.replace(verdict.1, verdict.0)
    })
  let reached = case request.route {
    route.Proxy(..) -> option.from_result(list.first(pinned))
    route.Direct -> None
  }
  case pinned, verdicts {
    [], [#(_, Error(why)), ..] -> Error(RequestRefused(why))
    _, _ -> Ok(#(Request(..request, reached:), pinned))
  }
}

/// Whether albedo resolves the host of `request` before it connects.
fn resolves(request: Request) -> Bool {
  case request.route {
    route.Direct -> option.is_some(request.admit)
    route.Proxy(route.Socks5, ..) ->
      option.is_some(request.admit) || option.is_some(request.guard)
    route.Proxy(..) -> False
  }
}

/// What `admit` says of `peer`, which any peer passes without one.
fn verdict(admit: Option(Guard), peer: Peer) -> Result(Nil, String) {
  case admit {
    Some(admit) -> check(admit, peer)
    None -> Ok(Nil)
  }
}

fn connect_socket(
  request: Request,
  pinned: List(Address),
  timeout_ms: Int,
) -> Result(Socket, Dynamic) {
  let options = [
    Binary,
    Active(False),
    Packet(otp.Raw),
    Nodelay(True),
    SendTimeout(timeout_ms),
    SendTimeoutClose(True),
    ..keepalive(timeout_ms)
  ]
  // The host as it reaches the resolver: its bytes read as Latin-1
  // characters.
  let host = binary_to_list(request.host)
  let tls_options = {
    use Nil <- result.try(ensure_tls(request.transport))
    tls_options(request.transport, host, request.trust)
  }
  case tls_options {
    Ok(tls_options) -> {
      let endpoint =
        connect.Endpoint(
          request.transport,
          charlist.to_string(host),
          request.port,
          pinned,
        )
      case
        connect.connect(
          endpoint,
          coerce(options),
          coerce(tls_options),
          timeout_ms,
          request.route,
        )
      {
        Ok(connected) -> {
          let #(_, raw): #(Dynamic, Socket) = coerce(connected)
          Ok(raw)
        }
        Error(connect.DeadlineExpired) ->
          Error(atom.to_dynamic(atom.create("timeout")))
        Error(connect.ConnectionFailed(reason)) -> Error(coerce(reason))
      }
    }
    Error(reason) -> Error(reason)
  }
}

fn ensure_tls(transport: Transport) -> Result(Nil, Dynamic) {
  case transport {
    Tcp -> Ok(Nil)
    Tls ->
      case otp.ensure_all_started(otp.Ssl) {
        Ok(_) -> Ok(Nil)
        Error(reason) -> Error(coerce(SslNotStarted(reason)))
      }
  }
}

// A response body may stay silent for as long as the server takes, so
// after its headers the client waits on the connection rather than on data:
// TCP keepalive probes the peer once the socket has been idle for the
// timeout, and a peer that stops answering closes the socket within another
// timeout. The probe settings are raw options where the platform's numbers
// are known; elsewhere the OS defaults apply.
fn keepalive(timeout_ms: Int) -> List(SocketOption) {
  let idle = int.max(1, timeout_ms / 1000)
  let interval = int.max(1, idle / 4)
  let probes = 4
  let raw = case albedo_env.os_type() {
    albedo_env.Unix("darwin") -> [
      #(6, 0x10, idle),
      #(6, 0x101, interval),
      #(6, 0x102, probes),
    ]
    albedo_env.Unix("linux") -> [
      #(6, 4, idle),
      #(6, 5, interval),
      #(6, 6, probes),
    ]
    _ -> []
  }
  [
    Keepalive(True),
    ..list.map(raw, fn(option) {
      let #(protocol, name, value) = option
      Raw(protocol, name, <<value:size(32)-native>>)
    })
  ]
}

// Verified against the request's trusted roots with HTTPS hostname matching;
// SNI names the host unless it is an IP address. Roots that cannot be read,
// such as an OS store OTP finds no certificates in, fail the connection.
fn tls_options(
  transport: Transport,
  host: Charlist,
  trust: Trust,
) -> Result(List(TlsOption), Dynamic) {
  case transport {
    Tcp -> Ok([])
    Tls -> {
      use roots <- result.try(
        albedo_protect.rescue(fn() { tls.roots(trust) })
        |> result.map_error(fn(crash) { crash.reason }),
      )
      let sni = case parse_address(host) {
        Ok(_) -> []
        Error(_) -> [ServerNameIndication(host)]
      }
      Ok([
        Verify(otp.VerifyPeer),
        Cacerts(roots),
        CustomizeHostnameCheck([
          MatchFun(otp.pkix_verify_hostname_match_fun(otp.Https)),
        ]),
        AlpnAdvertisedProtocols([<<"http/1.1":utf8>>]),
        ..sni
      ])
    }
  }
}

// Sends the request and starts reading its response.
fn start(
  request: Request,
  connected: Socket,
  headers: List(#(String, String)),
  body: StringTree,
  timeout_ms: Int,
  pooled: Bool,
) -> Result(State, Error) {
  let transport = request.transport
  case protect(fn() { send_request(request, connected, headers, body) }) {
    Ok(Ok(Nil)) ->
      case socket.active(transport, connected, active_count) {
        Ok(Nil) ->
          Ok(State(
            socket: connected,
            transport:,
            key: key(request),
            timeout: timeout_ms,
            phase: ReadingHead(<<>>),
            reusable: False,
            poolable: True,
            guard: request.guard,
            retry: case pooled, request.guard {
              True, None ->
                Some(Retry(request, headers, request_body.compact(body)))
              _, _ -> None
            },
            body_wait: None,
            receive_deadline: None,
          ))
        Error(reason) -> {
          failed_socket(request, connected)
          Error(TransportError(failure("request failed", reason)))
        }
      }
    Ok(Error(Refused(why))) -> {
      socket.discard(transport, connected)
      Error(RequestRefused(why))
    }
    Ok(Error(SendFailed(why))) -> {
      failed_socket(request, connected)
      Error(TransportError(why))
    }
    Error(Nil) -> {
      failed_socket(request, connected)
      Error(TransportError("request failed"))
    }
  }
}

fn failed_socket(request: Request, connected: Socket) -> Nil {
  case request.guard {
    None -> socket.close(request.transport, connected)
    Some(_) -> socket.discard(request.transport, connected)
  }
}

fn send_request(
  request: Request,
  connected: Socket,
  headers: List(#(String, String)),
  body: StringTree,
) -> Result(Nil, SendFailure) {
  case request_body.prepare(body) {
    Error(invalid) -> Error(SendFailed(request_body.describe(invalid)))
    Ok(#(length, prepared)) ->
      send_prepared(request, connected, headers, length, prepared)
  }
}

fn send_prepared(
  request: Request,
  connected: Socket,
  headers: List(#(String, String)),
  length: Int,
  prepared: request_body.Prepared,
) -> Result(Nil, SendFailure) {
  let head =
    wire.request_head(
      request.method,
      request.target,
      request.transport,
      request.host,
      request.port,
      headers,
      length,
    )
  // No HTTP head or body bytes precede this check, including on pool reuse.
  case check_guard(request, connected) {
    Error(why) -> Error(Refused(why))
    Ok(Nil) ->
      case socket.send(request.transport, connected, head) {
        Error(reason) -> Error(SendFailed(failure("request failed", reason)))
        Ok(Nil) ->
          case
            request_body.write(prepared, socket.send(
              request.transport,
              connected,
              _,
            ))
          {
            Ok(Nil) -> Ok(Nil)
            Error(request_body.SendError(reason)) ->
              Error(SendFailed(failure("request failed", reason)))
            Error(request_body.WriteInvalid(invalid)) ->
              Error(SendFailed(request_body.describe(invalid)))
          }
      }
  }
}

// The caller supplies only display-safe refusal text. A check that raises,
// or a socket whose peer cannot be read, never leaks its details into the
// error.
fn check_guard(request: Request, connected: Socket) -> Result(Nil, String) {
  let peer = case request.route, request.reached {
    route.Direct, _ ->
      socket.peer(request.transport, connected) |> result.map(Reached)
    route.Proxy(..), Some(reached) -> Ok(Reached(reached))
    route.Proxy(route.Socks5, ..), None -> Error(Nil)
    route.Proxy(..), None -> Ok(Proxied)
  }
  case request.guard, peer {
    None, _ -> Ok(Nil)
    Some(guard), Ok(peer) -> check(guard, peer)
    Some(_), Error(Nil) -> Error("request guard failed")
  }
}

fn check(guard: Guard, peer: Peer) -> Result(Nil, String) {
  case protect(fn() { guard(peer) }) {
    Ok(result) -> result
    Error(Nil) -> Error("request guard failed")
  }
}

fn nxdomain() -> Dynamic {
  atom.to_dynamic(atom.create("nxdomain"))
}

fn key(request: Request) -> pool.Key {
  #(request.transport, request.host, request.port, request.route, request.trust)
}

/// Wait for the next response headers or body chunk. The header timeout
/// defaults to the open timeout. Once headers arrive, a body chunk can wait
/// as long as the connection is alive.
pub fn receive(connection: Connection) -> Result(Message, Error) {
  use <- bool.guard(
    when: connection.owner != process.self(),
    return: Error(TransportError(
      "connection used by a process that does not own it",
    )),
  )
  case load(connection.ref) {
    None -> Error(TransportError("connection already closed"))
    Some(state) ->
      case next(state) {
        Ok(#(message, state)) -> {
          store(connection.ref, state)
          Ok(message)
        }
        Error(#(error, state)) -> {
          store(connection.ref, State(..state, phase: Failed))
          Error(error)
        }
      }
  }
}

/// `receive`, waiting at most `timeout_ms` for each read, body chunks
/// included, instead of the budget the connection was opened with.
pub fn receive_within(
  connection: Connection,
  timeout_ms: Int,
) -> Result(Message, Error) {
  case connection.owner == process.self() && timeout_ms > 0 {
    False -> receive(connection)
    True ->
      case load(connection.ref) {
        None -> receive(connection)
        Some(state) -> {
          let opened = state.timeout
          store(
            connection.ref,
            State(..state, timeout: timeout_ms, body_wait: Some(timeout_ms)),
          )
          let result = receive(connection)
          case load(connection.ref) {
            Some(after) ->
              store(
                connection.ref,
                State(..after, timeout: opened, body_wait: None),
              )
            None -> Nil
          }
          result
        }
      }
  }
}

/// `receive_within`, first holding a body's bytes until `until_ms`
/// (monotonic), so a fast stream's packets arrive as one read instead of one
/// wake each. A connection still reading its head reads as before.
pub fn receive_gathered(
  connection: Connection,
  timeout_ms: Int,
  until_ms: Int,
) -> Result(Message, Error) {
  let hold = until_ms - albedo_clock.monotonic_ms()
  case connection.owner == process.self() && hold > 0, load(connection.ref) {
    True, Some(State(phase: ReadingBody(frame, buffer), ..) as state) -> {
      let bytes =
        socket.gather(state.transport, state.socket, hold, active_count)
      store(
        connection.ref,
        State(..state, phase: ReadingBody(frame, <<buffer:bits, bytes:bits>>)),
      )
      receive_within(connection, timeout_ms)
    }
    _, _ -> receive_within(connection, timeout_ms)
  }
}

/// Receive headers or bytes before an absolute monotonic deadline. Partial
/// HTTP headers/chunk framing cannot restart this budget. Existing relative
/// receive APIs keep their current behavior.
pub fn receive_until(
  connection: Connection,
  deadline_ms: Int,
) -> Result(Message, Error) {
  use <- bool.guard(
    when: connection.owner != process.self(),
    return: Error(InvalidUrl),
  )
  case load(connection.ref) {
    None -> receive(connection)
    Some(state) -> {
      store(connection.ref, State(..state, receive_deadline: Some(deadline_ms)))
      let result = case albedo_clock.monotonic_ms() >= deadline_ms {
        True -> Error(TimedOut)
        False -> receive(connection)
      }
      case load(connection.ref) {
        Some(after) ->
          store(connection.ref, State(..after, receive_deadline: None))
        None -> Nil
      }
      case albedo_clock.monotonic_ms() >= deadline_ms {
        True -> Error(TimedOut)
        False -> result
      }
    }
  }
}

fn next(state: State) -> Result(#(Message, State), #(Error, State)) {
  case state.phase {
    Failed -> Error(#(TransportError("response failed earlier"), state))
    ReadingHead(buffer) -> next_head(state, buffer)
    ReadingBody(frame, buffer) -> next_body(state, frame, buffer)
  }
}

fn next_head(
  state: State,
  buffer: BitArray,
) -> Result(#(Message, State), #(Error, State)) {
  case response_head(buffer) {
    Head(version, status, headers, rest) ->
      handle_head(state, version, status, headers, rest)
    More ->
      case bit_array.byte_size(buffer) > framing.max_head {
        True ->
          Error(#(TransportError("response failed: head too large"), state))
        False ->
          await(state, buffer, ReadingHead, ClosedEarly, Some(state.timeout))
      }
    HeadError(reason) ->
      Error(#(TransportError(failure("response failed", reason)), state))
  }
}

fn handle_head(
  state: State,
  version: #(Int, Int),
  status: Int,
  headers: List(#(String, String)),
  rest: BitArray,
) -> Result(#(Message, State), #(Error, State)) {
  // An interim response; the final one follows.
  case wire.is_interim_status(status) {
    True -> next(State(..state, phase: ReadingHead(rest)))
    False -> {
      let frame = framing.of(status, headers)
      let reusable = wire.is_reusable(version, frame, headers)
      Ok(#(
        Headers(status, headers, frame == framing.Done),
        State(..state, phase: ReadingBody(frame, rest), reusable:),
      ))
    }
  }
}

fn next_body(
  state: State,
  frame: Framing,
  buffer: BitArray,
) -> Result(#(Message, State), #(Error, State)) {
  case framing.unframe(frame, buffer) {
    Ok(#(data, after, rest)) if data != [] || after == framing.Done ->
      Ok(#(
        Data(payload(data), after == framing.Done),
        State(..state, phase: ReadingBody(after, rest)),
      ))
    Ok(#(_, after, rest)) -> {
      let on_close = case after {
        framing.Close -> EndsBody
        _ -> ClosedEarly
      }
      // Servers that buffer a whole tool call send nothing while they
      // generate it; keepalive, not a deadline, finds a dead peer,
      // unless the caller set a budget for this read.
      await(
        state,
        rest,
        fn(more) { ReadingBody(after, more) },
        on_close,
        state.body_wait,
      )
    }
    Error(reason) ->
      Error(#(TransportError("response failed: " <> reason), state))
  }
}

fn payload(data: List(BitArray)) -> BitArray {
  case data {
    [] -> <<>>
    [data] -> data
    _ -> bit_array.concat(data)
  }
}

// Waits up to `wait` ms, or forever for None, for more bytes after
// `buffer`, then reads on from `phase(bytes)`. A close ends a
// close-delimited body and fails any other response.
fn await(
  state: State,
  buffer: BitArray,
  phase: fn(BitArray) -> Phase,
  on_close: OnClose,
  wait: Option(Int),
) -> Result(#(Message, State), #(Error, State)) {
  case
    wire.effective_wait(
      state.receive_deadline,
      albedo_clock.monotonic_ms(),
      wait,
    )
  {
    Ok(wait) -> await_bytes(state, buffer, phase, on_close, wait)
    Error(Nil) -> Error(#(TimedOut, state))
  }
}

fn await_bytes(
  state: State,
  buffer: BitArray,
  phase: fn(BitArray) -> Phase,
  on_close: OnClose,
  wait: Option(Int),
) -> Result(#(Message, State), #(Error, State)) {
  case socket.await(state.transport, state.socket, wait) {
    socket.Bytes(bytes) -> {
      let more = case buffer {
        <<>> -> bytes
        _ -> <<buffer:bits, bytes:bits>>
      }
      next(State(..state, phase: phase(more), retry: None))
    }
    socket.Passive ->
      case socket.active(state.transport, state.socket, active_count) {
        Ok(Nil) -> await(state, buffer, phase, on_close, wait)
        Error(_) -> closed(state, on_close)
      }
    socket.Closed -> closed(state, on_close)
    socket.SocketError(reason) ->
      case state.retry {
        Some(_) -> closed(state, on_close)
        None ->
          Error(#(TransportError(failure("response failed", reason)), state))
      }
    socket.Timeout -> Error(#(TimedOut, state))
  }
}

fn closed(
  state: State,
  on_close: OnClose,
) -> Result(#(Message, State), #(Error, State)) {
  case on_close, state.retry {
    EndsBody, _ ->
      Ok(#(
        Data(<<>>, True),
        State(..state, phase: ReadingBody(framing.Done, <<>>)),
      ))
    // A pooled connection the server had already closed: nothing came back,
    // so the request never reached it.
    ClosedEarly, Some(Retry(request, headers, body)) -> {
      socket.discard(state.transport, state.socket)
      case fresh(request, headers, body, state.timeout) {
        Ok(fresh) ->
          next(State(..fresh, receive_deadline: state.receive_deadline))
        Error(error) -> Error(#(error, state))
      }
    }
    ClosedEarly, None ->
      Error(#(
        TransportError(
          "response failed: the connection closed before the response ended",
        ),
        state,
      ))
  }
}

/// Close the connection, or keep it for the next request to the same host
/// when its whole response was read, and discard its pending messages.
pub fn close(connection: Connection) -> Nil {
  close_finished(connection, False)
}

/// Run a callback and close the connection whether it returns or raises. A
/// callback that returns Ok keeps the connection for the next request even
/// when the response's last bytes have not been read yet; the pool reads
/// that rest. Anything else, such as a cancelled stream, closes the socket
/// so the server stops sending.
pub fn with_connection(connection: Connection, run: fn() -> value) -> value {
  let result = on_raise(run, fn() { close_finished(connection, False) })
  let value: Dynamic = coerce(result)
  close_finished(
    connection,
    is_tuple(value)
      && tuple_size(value) >= 1
      && element(1, value) == atom.to_dynamic(atom.create("ok")),
  )
  result
}

/// Like with_connection, but every error or raised callback discards the
/// socket even after HTTP EOF. Protocols that validate a complete response
/// before settling a turn use this to avoid pooling cancelled/invalid output.
pub fn with_connection_discard_errors(
  connection: Connection,
  run: fn() -> value,
) -> value {
  let result = on_raise(run, fn() { discard_connection(connection) })
  let value: Dynamic = coerce(result)
  case
    is_tuple(value)
    && tuple_size(value) == 2
    && element(1, value) == atom.to_dynamic(atom.create("ok"))
  {
    True -> close_finished(connection, True)
    False -> discard_connection(connection)
  }
  result
}

fn discard_connection(connection: Connection) -> Nil {
  use <- bool.guard(when: connection.owner != process.self(), return: Nil)
  case take(connection.ref) {
    Some(state) -> socket.discard(state.transport, state.socket)
    None -> Nil
  }
}

// Closes the connection, or leaves it with the pool when its response ended
// cleanly, or the caller finished with it, on a connection the server keeps
// open.
fn close_finished(connection: Connection, finished: Bool) -> Nil {
  use <- bool.guard(when: connection.owner != process.self(), return: Nil)
  case take(connection.ref) {
    Some(
      State(
        reusable: True,
        poolable: True,
        phase: ReadingBody(frame, buffer),
        ..,
      ) as state,
    )
      if finished || frame == framing.Done
    -> release(state, frame, buffer)
    Some(state) -> socket.discard(state.transport, state.socket)
    None -> Nil
  }
}

// Hands a kept-alive socket to the pool with any bytes already delivered.
fn release(state: State, frame: Framing, buffer: BitArray) -> Nil {
  case socket.passive(state.transport, state.socket) {
    Ok(Nil) ->
      case collect(state.transport, state.socket, buffer) {
        Ok(rest) ->
          pool.checkin(state.key, state.transport, state.socket, frame, rest)
        Error(Nil) -> socket.discard(state.transport, state.socket)
      }
    Error(_) -> socket.discard(state.transport, state.socket)
  }
}

fn collect(
  transport: Transport,
  connected: Socket,
  buffer: BitArray,
) -> Result(BitArray, Nil) {
  case socket.await(transport, connected, Some(0)) {
    socket.Bytes(bytes) ->
      collect(transport, connected, <<buffer:bits, bytes:bits>>)
    socket.Passive -> collect(transport, connected, buffer)
    socket.Closed | socket.SocketError(_) -> Error(Nil)
    socket.Timeout -> Ok(buffer)
  }
}

fn parse_url(
  url: String,
  method: String,
  options: Options,
) -> Result(Request, Nil) {
  use parsed <- result.map(wire.parse_url(url))
  Request(
    transport: parsed.transport,
    host: parsed.host,
    port: parsed.port,
    target: parsed.target,
    method:,
    admit: options.admit,
    guard: options.guard,
    route: options.route,
    trust: options.trust,
    reached: None,
  )
}

fn failure(context: String, reason: Dynamic) -> String {
  let detail =
    text.to_string(io_lib_format("~0p", [reason]))
    |> result.lazy_unwrap(fn() { albedo_protect.describe(reason) })
  let hint = case has_bytes(detail, "bad_record_mac") {
    True ->
      "TLS record authentication failed (network or TLS intermediary; not a Codex API error); "
    False -> ""
  }
  context <> ": " <> hint <> detail
}

fn atom_named(value: Dynamic) -> Result(String, Nil) {
  use <- bool.guard(when: !is_atom(value), return: Error(Nil))
  Ok(atom.to_string(coerce(value)))
}

// Whether `text` holds the bytes of `part`. `string.contains` matches whole
// grapheme clusters, so it would miss a CR inside CRLF.
fn has_bytes(text: String, part: String) -> Bool {
  binary_match(text, part) != coerce(Nomatch)
}

type Nomatch {
  Nomatch
}

@external(erlang, "binary", "match")
fn binary_match(subject: String, pattern: String) -> Dynamic

/// What this package's tests check of an open connection's state: its
/// socket, its network timeout, its admission check, and whether it still
/// holds its request to send again.
@internal
pub type Inspection {
  Inspection(
    socket: Socket,
    timeout: Int,
    guard: Option(Guard),
    replayable: Bool,
  )
}

/// The state of `connection`, or `None` when it is closed or the calling
/// process does not own it.
@internal
pub fn inspect(connection: Connection) -> Option(Inspection) {
  use <- bool.guard(connection.owner != process.self(), None)
  use state <- option.map(load(connection.ref))
  Inspection(
    socket: state.socket,
    timeout: state.timeout,
    guard: state.guard,
    replayable: option.is_some(state.retry),
  )
}

fn load(ref: Reference) -> Option(State) {
  let value = get(AlbedoHttpState(ref))
  case value == coerce(Undefined) {
    True -> None
    False -> Some(coerce(value))
  }
}

fn take(ref: Reference) -> Option(State) {
  let value = erase(AlbedoHttpState(ref))
  case value == coerce(Undefined) {
    True -> None
    False -> Some(coerce(value))
  }
}

fn store(ref: Reference, state: State) -> Nil {
  put(AlbedoHttpState(ref), state)
  Nil
}

/// `run`'s value, or `Error(Nil)` when it raised. The details of the
/// exception never reach a provider error.
fn protect(run: fn() -> a) -> Result(a, Nil) {
  albedo_protect.rescue(run) |> result.replace_error(Nil)
}

/// Runs `run`. When it raises, runs `cleanup` and raises the same exception.
fn on_raise(run: fn() -> a, cleanup: fn() -> Nil) -> a {
  case albedo_protect.rescue(run) {
    Ok(value) -> value
    Error(crash) -> {
      cleanup()
      albedo_protect.raise(crash)
    }
  }
}

/// The response's status line and headers, with lowercase header names and
/// the bytes after them, `More` when `buffer` ends inside the head, or why
/// it is not a head.
fn response_head(buffer: BitArray) -> Head {
  let decoded = decode_packet(HttpBin, buffer, [])
  case packet_outcome(decoded) {
    "ok" -> {
      let status_line = {
        use kind <- decode.field(0, atom.decoder())
        use version <- decode.field(1, {
          use major <- decode.field(0, decode.int)
          use minor <- decode.field(1, decode.int)
          decode.success(#(major, minor))
        })
        use status <- decode.field(2, decode.int)
        case atom.to_string(kind) {
          "http_response" -> decode.success(#(version, status))
          _ -> decode.failure(#(#(0, 0), 0), "status line")
        }
      }
      case decode.run(element(2, decoded), status_line) {
        Ok(#(version, status)) ->
          response_headers(coerce(element(3, decoded)), version, status, [])
        Error(_) ->
          HeadError(atom.to_dynamic(atom.create("malformed_status_line")))
      }
    }
    "more" -> More
    _ -> HeadError(element(2, decoded))
  }
}

fn response_headers(
  buffer: BitArray,
  version: #(Int, Int),
  status: Int,
  headers: List(#(String, String)),
) -> Head {
  let decoded = decode_packet(HttphBin, buffer, [])
  case packet_outcome(decoded) {
    "ok" -> {
      let packet = element(2, decoded)
      let rest: BitArray = coerce(element(3, decoded))
      use <- bool.lazy_guard(
        when: packet == atom.to_dynamic(atom.create("http_eoh")),
        return: fn() { Head(version, status, list.reverse(headers), rest) },
      )
      case decode.run(packet, header_decoder()) {
        Ok(header) ->
          response_headers(rest, version, status, [header, ..headers])
        Error(_) -> HeadError(atom.to_dynamic(atom.create("malformed_header")))
      }
    }
    "more" -> More
    _ -> HeadError(element(2, decoded))
  }
}

fn header_decoder() -> decode.Decoder(#(String, String)) {
  use kind <- decode.field(0, atom.decoder())
  use name <- decode.field(2, header_name())
  use value <- decode.field(4, raw_text())
  case atom.to_string(kind) {
    "http_header" -> decode.success(#(name, value))
    _ -> decode.failure(#("", ""), "header")
  }
}

/// A header name in lowercase: decode_packet names well-known headers with
/// an atom and the rest with a binary.
fn header_name() -> decode.Decoder(String) {
  decode.one_of(decode.map(atom.decoder(), atom.to_string), [raw_text()])
  |> decode.map(string.lowercase)
}

/// Header bytes as text. A header that is not UTF-8 makes the response
/// malformed, an error the caller sees rather than one raised by the first
/// string function that reads it.
fn raw_text() -> decode.Decoder(String) {
  use bytes <- decode.then(decode.bit_array)
  case bit_array.to_string(bytes) {
    Ok(text) -> decode.success(text)
    Error(Nil) -> decode.failure("", "UTF-8 header")
  }
}

/// `ok`, `more` or `error`, the first element of a decode_packet answer.
fn packet_outcome(decoded: Dynamic) -> String {
  atom.to_string(coerce(element(1, decoded)))
}

type PacketType {
  HttpBin
  HttphBin
}

@external(erlang, "erlang", "decode_packet")
fn decode_packet(
  kind: PacketType,
  buffer: BitArray,
  options: List(Nil),
) -> Dynamic

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect() -> Bool

@external(erlang, "erlang", "put")
fn put(key: StateKey, state: State) -> Dynamic

@external(erlang, "erlang", "get")
fn get(key: StateKey) -> Dynamic

@external(erlang, "erlang", "erase")
fn erase(key: StateKey) -> Dynamic

@external(erlang, "erlang", "is_tuple")
fn is_tuple(value: Dynamic) -> Bool

@external(erlang, "erlang", "tuple_size")
fn tuple_size(value: Dynamic) -> Int

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> Dynamic

@external(erlang, "erlang", "is_binary")
fn is_binary(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_atom")
fn is_atom(value: Dynamic) -> Bool

@external(erlang, "erlang", "binary_to_list")
fn binary_to_list(text: String) -> Charlist

@external(erlang, "io_lib", "format")
fn io_lib_format(format: String, arguments: List(Dynamic)) -> Dynamic

@external(erlang, "inet", "parse_address")
fn parse_address(host: Charlist) -> Result(Dynamic, Dynamic)

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
