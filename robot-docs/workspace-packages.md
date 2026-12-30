# Workspace packages

A workspace package is a Gleam package in this repository that albedo depends on
and that other projects could use. Each package lives in its own directory under
[packages/](../packages), with its own `gleam.toml`, manifest, sources, tests,
and Nix derivation.

## Repository layout

The daemon Gleam project lives in `apps/albedo`. General libraries live in
`packages/<package>`, and each extension lives in `extensions/<name>` with the
package name `albedo_ext_<name>`. Each Gleam tool under `tools/` keeps its own
`gleam.toml`. Source modules live under `src/<package>` and tests live under
`test/<package>`, beside the top module and test entry point.

`cli/` and `web/` own the clients, while `python/` owns the kernel and Python
helpers. The daemon's `priv/python` symlink exposes that tree through the
existing host resource contract, and sealed snapshots and shipments copy those
resources into their own `priv/python` directory. Other shipped assets stay in
`apps/albedo/priv`.

`e2e/` owns the real-daemon Python scenarios, and `perf/` owns performance
measurements. Repository-wide validation scripts and Python harness checks
remain in `test/`. The daemon's Gleam tests and persisted fixtures live in
`apps/albedo/test`.

Run `nix develop -c ./test.sh` and `nix fmt` from the repository root, and run
`gleam check`, `gleam test`, and `gleam deps download` from the relevant Gleam
project root. From the repository root, use
`nix develop -c sh -c 'cd apps/albedo && gleam test'` for the daemon suite and
`test/packages.sh check` or `test/packages.sh test` for libraries and
extensions. `tools/lint/test.sh` runs the lint tool's rule suites from the
repository root. See
[typed SQLite queries](migrations.md#generate-typed-queries) for the Marmot
development tool and generation check.

## Current packages

### General helper packages

Eleven packages hold albedo's general helpers. Each module lives under its
package's name, so the module `albedo_process/memo` compiles to the atom
`albedo_process@memo`.

- [`albedo_protect`](../packages/albedo_protect/src/albedo_protect.gleam)
  catches crashes and runs cleanup. `attempt` and `guarded` return a callback's
  crash as a value, `rescue` and `raise` catch and re-raise one unchanged, and
  `finally` runs cleanup however a callback ends. Its catches live in
  `albedo_protect_ffi.erl`.
- [`albedo_clock`](../packages/albedo_clock/src/albedo_clock.gleam) provides
  system and monotonic clocks in explicit units, `send_after` and `sleep`
  through `delay_ms`, calendar parts, `utc_iso`, `format_rfc3339`, and
  `parse_rfc3339`. `set_scale` and `scale` set and read the VM's timer scale,
  and the package reads no environment variables. See
  [clocks](runtime.md#clocks).
- [`albedo_bytes`](../packages/albedo_bytes/src/albedo_bytes.gleam) compacts,
  validates, and searches binaries for protocol decoders, provides
  `base64_decode` and `base64_url_decode` for standard and URL-safe base64,
  `utf8_lossy` for lossy UTF-8 decoding with `U+FFFD` replacement, and
  `utf8_lossy_prefix` to decode only a bounded prefix of untrusted output. Its
  submodules `albedo_bytes/scalars`, `text`, `digest`, `ids`, `zlib`, `term`,
  and `term_codec` provide scalar-bounded slicing and byte-bounded scalar
  prefixes (`scalars.take_bytes`), native character data, hashes and encodings,
  random and seeded IDs, bounded inflation, term ordering, and safe
  external-term decoding.
  [`packed`](../packages/albedo_bytes/src/albedo_bytes/packed.gleam) stores
  individual values as bounded, checksummed zstd frames.
- [`albedo_env`](../packages/albedo_env/src/albedo_env.gleam) reads and edits
  environment variables and host OS identity. `lookup` distinguishes an unset
  variable from an empty one, `get` reads both as `""`, `set` and `unset` change
  one, `os_pid` returns the VM's OS process ID, `os_type` returns its `OsFamily`
  (`Unix(name)` or `Win32(name)`), and `albedo_env/log` logs a message.
- [`albedo_process`](../packages/albedo_process/src/albedo_process.gleam) labels
  processes, names callbacks, generates VM-unique integers (`unique_integer`,
  `unique_positive_integer`, and `unique_monotonic_positive_integer`),
  `collect_over` garbage-collects the calling process once its heap and
  referenced off-heap binaries pass a combined size, `limit_memory` has the
  runtime kill the caller at collection above a set limit, `unlink_and_kill`
  unlinks and kills a linked process without taking the caller down, and
  `start_linked_worker` starts a linked worker with a subject handshake and
  timeout cleanup.
  - `albedo_process/actor_call` makes monitored calls, `memo` keeps expiring
    values under the registered owner `albedo_process_memo`, and `lock` holds a
    mutex per key under the registered owner `albedo_process_lock`.
  - `parallel` maps over items in bounded linked workers, and `map_carrying`
    accepts a `carry` that captures the caller's context for each call. Use
    `map_prepared` to select the input in the caller as each slot opens. Only
    the returned call goes to the worker.
  - `once` runs one background job at a time per key, claimed in the ETS table
    `albedo_process_once`. `subscriptions` wakes the current subscribers to a
    key once each through the ETS table `albedo_process_subscriptions`.
  - `albedo_process/registry` keeps keyed values in an ETS table named by its
    caller, such as albedo's `albedo_mailbox`. A typed `Registry(key, value)`
    handle registers, forgets, and looks up entries. `call` and `call_with` run
    a stored zero-argument or one-argument closure, returning the caller's
    `missing` when none exists or its arity differs and `crashed` when it
    raises. The package adds no table name of its own because the owning module
    names each table and builds its single handle. The first caller that finds
    no table creates it in an unlinked owner that idles for the VM's lifetime,
    and killing that owner drops its entries.
  - `atomic` wraps lock-free 64-bit BEAM `atomics` arrays, `pinned` keeps values
    for the VM's lifetime in persistent terms, `flag` sets flags in the calling
    process's dictionary, `local` stores typed process-dictionary entries, and
    `within.run` runs work on a helper that it kills at a deadline.
- [`albedo_ports`](../packages/albedo_ports/src/albedo_ports.gleam) opens
  programs through ports with typed settings and events, selective reads, and
  deadline kills. `albedo_ports/subprocess` runs a bounded command with an
  environment allowlist, and `albedo_ports/unix_socket` reads a connected unix
  socket one newline-delimited line at a time.
- [`albedo_file`](../packages/albedo_file/src/albedo_file.gleam) provides whole,
  optional, reason-preserving (`read_detailed`), and byte-bounded reads by path,
  plus `read_link` and raw-byte `read_link_bytes` for symbolic link targets. It
  opens one descriptor for sequential chunk reads with `with_reader`. It also
  provides canonical root-contained resolution and bounded reads
  (`canonicalize`, `resolve_within`, and `read_within`), and `with_lock` per
  absolute path waiting `Forever` or `Within` a limit. For writes, it provides
  `write`, `write_synced`, `create_exclusive`, `append`, and atomic replacement
  (`replace` and synced 0600 `write_private`) through an exclusive temporary
  file whose mode is set before writing. It also provides directory, link,
  permission, and file helpers (`ensure_directory`, `make_parent`,
  `make_directory`, `change_mode`, `move`, `copy`, `make_link`, `make_symlink`,
  `remove`, `delete_directory`, and `delete_tree`), plus path helpers such as
  `join`, `dirname`, `basename`, `basename_without`, `rootname`,
  `rootname_without`, `absolute`, `absolute_from`, `is_absolute`, and
  `is_relative`. A failed write returns a typed `WriteError`, and `describe`
  formats its reason (or an `albedo_file/info` error's reason) as OTP does.
  - [`albedo_file/info`](../packages/albedo_file/src/albedo_file/info.gleam)
    performs one OTP metadata lookup per read, with or without following
    symbolic links, and lists directories (`list` decodes valid UTF-8 entry
    names and skips entries whose bytes are not valid UTF-8, while `list_strict`
    fails with `Unreadable(eilseq)` on any non-UTF-8 entry). A
    [thin binding](../packages/albedo_file/src/albedo_file_info_ffi.erl)
    extracts named fields (including `uid`) from OTP's `#file_info{}` record.
    OTP's `enoent` maps to `Missing`, while other failures return
    `Unreadable(reason)`.
  - [`albedo_file/revision`](../packages/albedo_file/src/albedo_file/revision.gleam)
    reads and sets a file's size and modification time.
  - [`albedo_file/journal`](../packages/albedo_file/src/albedo_file/journal.gleam)
    provides durable replacement of several files in one directory as a group.
    `commit` writes a durable private record holding every replacement before
    replacing any file, and `recover` finishes a recorded group however far it
    got. A `Journal` names the record, the atom tagging its term
    `{Tag, 1, Files}`, its size limit, and a `check` run before recording and
    before replay. Failures are typed and name the step, and the caller holds
    the lock.
- [`albedo_json`](../packages/albedo_json/src/albedo_json.gleam) decodes and
  encodes JSON. `decode` reads one JSON value into native terms and returns a
  typed `DuplicateKey`, `TrailingContent`, or `Invalid`, while `encode` and
  `to_json` write a native term. Because OTP's `json:decode/3` takes its object
  callbacks from Gleam, the package has no Erlang module, and albedo encodes
  native terms through it instead of binding `json:encode`.
  - [`albedo_json/fields`](../packages/albedo_json/src/albedo_json/fields.gleam)
    reads a field of a decoded object with one map lookup and one type test,
    returning `Error(Nil)` for any shape the matching `gleam/dynamic/decode`
    decoder would not accept as is, so provider streams read the common shape
    there and fall back to that decoder.
  - [`albedo_json/decoding`](../packages/albedo_json/src/albedo_json/decoding.gleam)
    formats a decode failure by its types and field path, never its values.
- [`albedo_sqlite`](../packages/albedo_sqlite/src/albedo_sqlite/readers.gleam)
  manages SQLite in WAL mode beside one writer.
  - [`albedo_sqlite.rows` and `run`](../packages/albedo_sqlite/src/albedo_sqlite.gleam)
    execute generated and raw SQL on a supplied connection and return SQLite
    error messages as strings. The caller owns the connection, transaction, and
    snapshot. `albedo_sqlite.exec` runs generated parameterless scripts in order
    and stops at the first SQLite error.
  - [`albedo_sqlite.autocommit`](../packages/albedo_sqlite/src/albedo_sqlite.gleam)
    reports whether a connection is outside every transaction by binding the
    esqlite driver under sqlight, which the package declares for it.
  - [`albedo_sqlite.close`](../packages/albedo_sqlite/src/albedo_sqlite.gleam)
    closes a connection before returning. esqlite finalizes a statement only
    when the garbage collector frees it, and `sqlight.close` leaves a connection
    open while one is outstanding. A collection does not finalize what it frees
    immediately, because the VM queues each finalizer on a scheduler and runs it
    later. `close` collects the calling process's garbage, waits until every
    scheduler has run the finalizers queued so far, and only then closes. Close
    every connection with `albedo_sqlite.close` from the process that ran its
    queries rather than with `sqlight.close`. A process that ran queries on a
    borrowed connection calls `albedo_sqlite.release` before handing it back so
    the borrower's garbage is collected and the owner's close waits for those
    finalizers too.
  - `albedo_sqlite/readers` is a pool of `query_only` connections that runs
    queued callbacks in arrival order, and `albedo_sqlite/checkpoint` backfills
    the WAL on its own connection with passive checkpoints without opening the
    `-shm` file. Both stop with the process that started them, return
    gleam_otp's `actor.StartError` on a failed start, and complete closing
    connections before `close` returns. The pool's process is labelled
    `albedo_sqlite_readers`.
- [`albedo_image`](../packages/albedo_image/src/albedo_image.gleam) inspects
  canonical base64 PNG, JPEG, and WebP data. `inspect` reads MIME type,
  dimensions, and decoded size under a caller's byte limit and verifies that the
  stream is whole. `matches` compares stored data against an `Image`, reading
  only a header prefix where possible.
- `albedo_web` provides server-side HTTP semantics over plain strings.
  [`albedo_web/accept`](../packages/albedo_web/src/albedo_web/accept.gleam)
  parses Accept-style headers into ranges with qualities, skipping empty
  elements, and returns the quality of a media type or content coding.
  [`albedo_web/etag`](../packages/albedo_web/src/albedo_web/etag.gleam) builds
  strong entity tags.
  [`albedo_web/byte_range`](../packages/albedo_web/src/albedo_web/byte_range.gleam)
  selects the one byte range a `Range` header asks for, or reports that the
  header is ignorable or unsatisfiable. It ignores a header with more than one
  range rather than answering `multipart/byteranges`. The history image route in
  [http_transcript.gleam](../apps/albedo/src/albedo/http/sessions/http_transcript.gleam)
  serves clips through it.

### HTTP API wire

- [`albedo_wire`](../packages/albedo_wire/README.md) contains the router,
  operation catalog, JSON codecs, schema validation and HTTP helpers that
  [the pinned generator](../nix/packages/gleam-openapi.nix) writes from
  [OpenAPI](../docs/openapi.yaml).
  [Generation](../packages/albedo_wire/generate.sh) includes socket event
  schemas and writes both encoders and decoders. The
  [daemon](../apps/albedo/gleam.toml), [SDK](../packages/albedo_sdk/gleam.toml)
  and [extension services](plugins.md#http-services) share its router, operation
  catalog and models. Albedo owns its manifest and tests.

### Test support

One package holds test support. Name it under `[dev_dependencies]` only.

- [`albedo_property`](../packages/albedo_property/src/albedo_property.gleam)
  runs `qcheck` properties under the repository's seed and budget convention,
  reporting the seed alongside qcheck's shrunk value on failure. See
  [seeds and budgets](testing.md#seeds-and-budgets).

### Outbound HTTP and SSE

Two packages implement albedo's outbound HTTP client and SSE parser:

- [`albedo_http`](../packages/albedo_http/src/albedo_http.gleam) is a streaming
  HTTP/1.1 client over a socket owned by the calling process. `open`,
  `open_method`, `open_fresh` and `open_once` take `Options` containing `route`,
  `trust`, `admit` and `guard`. `options()` is direct, trusts OTP's store, and
  checks nothing. `open_fresh` makes a connection for one request and closes it
  after: never taken from or given to the pool, never sent twice, and the
  request says `Connection: close`. For a fresh POST to a server that may take
  time to generate its response, `open_once_with_timeouts` sets separate
  connection and response-header timeouts. Use `receive_until` to enforce one
  deadline across the headers and body, and `receive_gathered` to hold a fast
  body's socket passive briefly so one read takes several packets. A response
  header that is not UTF-8 makes the response malformed, an error rather than a
  crash.
  - [`albedo_http/buffered`](../packages/albedo_http/src/albedo_http/buffered.gleam)
    reads a whole response via `send` under the same `Options`. A direct route
    without a guard goes through OTP's httpc, IPv6 first, with verified TLS from
    `trust` on every request so HTTPS redirects are verified too. A proxy route
    or a guarded request goes through the streaming client under one deadline.
    `send_fresh` sends one request through `open_fresh` on any route, follows no
    redirect, and fails with `TooLarge` once the body passes its bound, or
    before reading it when `Content-Length` already does. Failures are
    `UnsupportedMethod`, `Httpc(reason)`, `Stream(error)`, or `TooLarge`. Only
    the private `exchange` calls httpc.
  - [`albedo_http/route`](../packages/albedo_http/src/albedo_http/route.gleam)
    defines `Direct` or `Proxy(scheme, host, port)` over SOCKS5, SOCKS5 with
    remote names, or HTTP CONNECT. A kept connection is reused only on its own
    route.
  - [`albedo_http/tls`](../packages/albedo_http/src/albedo_http/tls.gleam)
    defines `SystemRoots` (OTP's `public_key:cacerts_get/0`) or `Roots(fn)`,
    read only when an HTTPS connection opens. Hostname and IP-literal
    certificate checks always apply.
  - `admit` checks where a new connection would go before it is made. On a
    direct or socks5 route it is told each address the host resolves to, and
    only those it admits are dialed; before an HTTP or socks5h proxy, which
    resolves the host itself, it is told `Proxied`. A refused request makes no
    connection, and a request with `admit` never takes a kept one.
  - `guard` is an admission check run on the connected socket before the first
    byte, told the `Peer`: `Reached(address)`, the address a direct connection
    reached or the one albedo resolved and asked a socks5 proxy for, or
    `Proxied`. A guarded request is never sent twice.
  - [`albedo_http/address`](../packages/albedo_http/src/albedo_http/address.gleam)
    reads a literal host as the resolver does (`127.1` and `0x7f.0.0.1` are
    127.0.0.1), resolves a name (`resolve`, both families under one deadline, a
    family the resolver fails to answer adding none), and gives an address's
    `zone`: `Public`, `Private` (RFC 1918, 100.64.0.0/10, fc00::/7), `Loopback`,
    or `Special` for any other special-purpose range, judging an IPv4 address
    embedded in IPv6 as itself.
  - [`albedo_http/body`](../packages/albedo_http/src/albedo_http/body.gleam)
    represents a body as iodata that may carry `deferred(size, read)` parts,
    read only while the body is written, and one
    `digest(init, update, emit, placeholder)` part computed over the whole body
    with its placeholder in place. `zstd` and `gzip` request compression, though
    a body with a deferred part is never compressed. For an empty plain body,
    the request head is the final socket write. `materialize` returns the exact
    bytes, and a broken rule returns a typed `Invalid`.
  - `connect`, `framing`, `pool`, `proxy`, and `socket` are internal modules,
    and the pool runs as the registered process `albedo_http_pool`.
- [`albedo_sse`](../packages/albedo_sse/src/albedo_sse.gleam) is an incremental
  Server-Sent Events parser. `feed` accepts body bytes split anywhere and
  returns the completed events, rejecting any event larger than the parser's
  limit.

### OAuth and JWT

Two packages hold OAuth client and JWT signing primitives:

- `albedo_oauth` contains two modules.
  - [`albedo_oauth/device`](../packages/albedo_oauth/src/albedo_oauth/device.gleam)
    implements RFC 8628 device authorization. `Flow` takes the server, paths,
    encoded bodies, headers, and `send` (a function from a `gleam/http` request
    to its response). `authorize` returns the codes, verification URL, interval,
    and expiry, and `await_token` polls, calling the caller's `wait` before each
    poll, until it receives the full token response. Failures return a typed
    `Error`.
  - [`albedo_oauth/listener`](../packages/albedo_oauth/src/albedo_oauth/listener.gleam)
    provides the loopback listener for a browser redirect, owned by the flow
    that calls `listen` and showing the `Pages` passed by the caller.
- [`albedo_jwt`](../packages/albedo_jwt/src/albedo_jwt.gleam) signs compact JWTs
  and payloads. `rs256` signs a compact JWT for the caller's claims using the
  single RSA key in a PKCS1 or PKCS8 PEM, and `sign` returns the bare RS256
  signature. A bad key returns a typed `InvalidKey`. The package binds
  `public_key` from Gleam.

### Local models

- [`albedo_local_models`](../packages/albedo_local_models/README.md) finds a
  pinned Hugging Face model in albedo's own folder or a Hugging Face cache, or
  downloads and verifies it. `look` reads sizes only, and `ensure` returns
  verified paths for [`albedo-model`](../native/model/README.md) to run. Nothing
  in the daemon uses it yet.

### Extension SDK

`albedo_sdk` holds the extension, plugin, command, tool, storage, settings,
credential, network, and content contracts along with the helpers extensions
share. See [SDK imports](extensions.md#sdk-imports-and-native-bindings) for the
module list. Albedo serves the SDK's host services, including the context
capabilities an extension [declares](extensions.md#extension-capabilities), the
[host resources](runtime.md#host-resources) installed once per VM, and the
[core table operations](extensions.md#core-table-operations) carried by a store.

The SDK's unit tests live in its `test/` directory. A test that starts a store
with core's table operations, installs host resources, or uses albedo's test
helpers stays in albedo's `test/`.

The SDK's modules live under `albedo_sdk/<name>`, compiled as the atom
`albedo_sdk@<name>`. Renaming one changes that atom, which boot lists, test
probes, and persisted-term decoders name, so a rename requires the checks in
[persisted terms](migrations.md#persisted-terms). The top module `albedo_sdk`
exports the `Extension` type alias, while `albedo_sdk/extension` owns its
constructors.

The SDK enforces albedo's network policy and wraps its host services:

- For device sign-in,
  [`oauth.device_start`](../packages/albedo_sdk/src/albedo_sdk/oauth.gleam)
  passes a `send` function through `sdk/http` so the configured route applies,
  supplies a `wait` that reports progress and wakes on submitted input, and
  formats each failure as text.
  [`oauth_flows`](../packages/albedo_sdk/src/albedo_sdk/oauth_flows.gleam)
  passes albedo's pages to the listener.
- For outbound HTTP, `sdk/network` resolves a service's route from settings, and
  [`network_context.connection_options`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam)
  passes the current route and the trusted roots lent through
  [`sdk/host_resources`](../packages/albedo_sdk/src/albedo_sdk/host_resources.gleam).
  [`sdk/http`](../packages/albedo_sdk/src/albedo_sdk/http.gleam) passes those
  options to `albedo_http/buffered` with `follow_redirects: False` on every call
  and formats its failures as text. Parallel map workers keep the caller's route
  by passing `network_context.carried` as `map_carrying`'s `carry`. A stored
  image is a deferred part, and Claude's billing digest is a digest part (see
  [provider requests](provider-requests.md#transport)).
- [`sdk/store`](../packages/albedo_sdk/src/albedo_sdk/store.gleam) owns the
  writer, grouped commits, post-commit `after_commit` callbacks, schema-batch
  initialisation (`initialise`), and the store's lifecycle (`stop_before_close`
  and `close`), carries `sdk/core_tables`, and starts `albedo_sqlite`'s reader
  pools and checkpointer.
- [`sdk/image`](../packages/albedo_sdk/src/albedo_sdk/image.gleam) applies the
  provider image and clip limits to `albedo_image` and builds the request's
  `albedo_model.Image`.
- [`sdk/http_api`](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam) decides
  which representations a route offers and returns its problems, preconditions,
  revision validators, and paging tokens.
- [`sdk/settings_store`](../packages/albedo_sdk/src/albedo_sdk/settings_store.gleam)
  holds the home's lock, passes `albedo_file/journal` its publishable documents,
  limits, and JSON-object check, and formats each failure as text.

### Model contracts and provider wires

Two packages hold the model contract that every provider protocol shares:

- [`albedo_model`](../packages/albedo_model/src/albedo_model.gleam) defines the
  provider-neutral request, its inputs, tools, and options, the stream events
  and finished turn that a provider returns, replay items, images, usage, and
  typed errors and refusals. The provider wire packages below encode and decode
  their protocols to and from these types. Because sessions persist some of its
  constructors as external terms, keep their names, field order, and arity fixed
  (see [persisted terms](migrations.md#persisted-terms)). Albedo imports this
  module as `types`.
  - [`albedo_model/reasoning`](../packages/albedo_model/src/albedo_model/reasoning.gleam)
    reads and retains compatible providers' reasoning fields.
  - [`replay`](../packages/albedo_model/src/albedo_model/replay.gleam) encodes
    and decodes replayed assistant messages and tool calls, and rewrites a tool
    call's input in any protocol's item using a caller's function.
  - [`refusal`](../packages/albedo_model/src/albedo_model/refusal.gleam) parses
    a provider's failure response once into a typed refusal.
  - [`cost`](../packages/albedo_model/src/albedo_model/cost.gleam) reads and
    sums the cost figures a route reports.
  - `ContentFiltered(category, explanation)` is the finish of a reply that the
    provider's filter blocked. It covers Anthropic's `stop_reason: "refusal"`,
    where a safety classifier stopped the reply, Gemini's `SAFETY` and related
    reasons, Bedrock's guardrails, and OpenAI's `content_filter`. A decoder
    builds it with `content_filtered` from what its wire gives. Both fields can
    be absent, and `category` is the provider's own name for the policy, passed
    through when Albedo does not know it. The model loop ends the turn with
    [`refusal.filtered`](../packages/albedo_model/src/albedo_model/refusal.gleam)
    as the reason and does not ask again. A model that declines in its own words
    is not a filter. Anthropic sends that as ordinary text with `end_turn`.
  - [`size`](../packages/albedo_model/src/albedo_model/size.gleam) is the single
    token estimator, returning a provider's count or a length measure corrected
    by the usage each route reports (learned in the `albedo_process/memo` table
    `size_corrections`).
- [`albedo_model_stream`](../packages/albedo_model_stream/src/albedo_model_stream.gleam)
  defines a provider stream's `Reducer`, which turns each payload of a response
  body into `albedo_model` events and settles the turn on a terminal payload or
  when the body ends. A wire builds one with `wrap` from a state value and its
  two transitions. Because the model loop runs any tool calls a turn carries
  regardless of its finish reason, a reducer publishes calls only from a turn
  that finished to call tools. A reply stopped by its token limit or by the
  provider's filter carries no calls, even when it had finished writing one, and
  its replay keeps no call blocks without results.
  - [`albedo_model_stream/http`](../packages/albedo_model_stream/src/albedo_model_stream/http.gleam)
    is the streaming HTTP pump every provider wire shares. `exchange` opens the
    request over the `Transport` its caller passes, the connection options, and
    a cap on every budget, reads the headers, feeds the body's frames to the
    reducer, and settles a turn only once the response is complete. A `Wire`
    supplies the framing, the payload each frame carries, and its response
    rules. `with_body` runs a request that expects a whole response body.

Provider wire packages encode an `albedo_model` request in one provider's
protocol and reduce its stream back over the `albedo_model_stream` pump. They
hold no provider identity, accounts, signing, or catalog policy, leaving those
to each provider's extension.

- [`albedo_openai`](../packages/albedo_openai/src/albedo_openai.gleam)
  implements the OpenAI-compatible Responses and Chat Completions wire. A
  `Client` names the protocol, base URL, API key, timeout, and event limit,
  while `stream`, `stream_with`, and `stream_encoded` send a request through
  `exchange`, which runs one streaming POST under the caller's `Transport`.
  - [`request`](../packages/albedo_openai/src/albedo_openai/request.gleam)
    encodes a request's fields and tools, `chat` and `responses` reduce each
    protocol's stream, and `stream` picks one by protocol.
  - [`bridge`](../packages/albedo_openai/src/albedo_openai/bridge.gleam) replays
    a portable Chat Completions history as Responses input and reduces a
    Responses stream back into one portable message. `count` builds the body of
    the Responses token-count endpoint, `catalog` reads `/models` lists,
    `attestation` splices a digest part into raw JSON. Its Erlang binding
    `albedo_openai_ffi` coalesces encoded request JSON.
  - [`headers`](../packages/albedo_openai/src/albedo_openai/headers.gleam)
    validates and expands a profile's custom HTTP headers with `{session_id}`
    and `{session_name}` placeholders for the provider extensions.
  - [`request_coding`](../packages/albedo_openai/src/albedo_openai/request_coding.gleam)
    reads a profile's `requestEncodings`, the body coding it chose for each base
    URL, for the same extensions.
- `albedo_anthropic` implements the Anthropic Messages wire.
  [`albedo_anthropic/request`](../packages/albedo_anthropic/src/albedo_anthropic/request.gleam)
  encodes a request and its cache breakpoints, `schema` reshapes tool schemas
  that Anthropic accepts and holds the adaptive-thinking fields, `stream`
  reduces a Messages stream, and `refusal` reads an error body into a typed
  refusal.
- `albedo_gemini` implements the Google `generateContent` wire.
  [`albedo_gemini/request`](../packages/albedo_gemini/src/albedo_gemini/request.gleam)
  encodes a request, `stream` reduces a streamed response, and `refusal` reads
  an error body into a typed refusal.

### Shared extension libraries and extensions

Three shared extension libraries hold code several extensions use. They sit in
the layer of the extension packages, depend on the SDK and the general packages,
and build no extension themselves (see
[shared extension libraries](extensions.md#shared-extension-libraries)):

- [`albedo_models_dev`](../packages/albedo_models_dev/src/albedo_models_dev.gleam)
  manages the models.dev catalogue, including its settings section, lookups,
  listings, and key environment.
  [`catalog`](../packages/albedo_models_dev/src/albedo_models_dev/catalog.gleam)
  decodes and trims the fetched catalog, while
  [`catalog_cache`](../packages/albedo_models_dev/src/albedo_models_dev/catalog_cache.gleam)
  keeps its parse per file revision and the saved index beside it as a
  [persisted term](migrations.md#persisted-terms). The `models` extension and
  provider extensions call it, and its unit tests run in its own `test/`.
- [`albedo_lcm`](../packages/albedo_lcm/src/albedo_lcm.gleam) implements the LCM
  compaction strategy, and
  [`albedo_lcm/graph`](../packages/albedo_lcm/src/albedo_lcm/graph.gleam)
  provides the summary graph shared by `coding-lcm`, `lcm-memory`, and
  `persistent-agent`. The graph's tables belong to `lcm-memory`.
- [`albedo_rolling`](../packages/albedo_rolling/src/albedo_rolling.gleam)
  implements the rolling compaction strategy, which `rolling` installs and
  snapcompact's text fallback runs. Its summary table belongs to `rolling`.
- [`albedo_questions`](../packages/albedo_questions/src/albedo_questions/ledger.gleam)
  holds structured question sets and their ledger, which `questions` serves and
  `discord` shows as cards. The table belongs to `questions`.

A library that touches tables keeps them under the extension that owns them so
their names and schemas remain unchanged when code moves, and runs its SQL under
that extension's handle
([shared library tables](extensions.md#shared-library-tables)). Because the LCM
and rolling strategies need a store with core's tables, their unit tests stay in
`apps/albedo/test/albedo/`, grouped by the subsystem they exercise.

Every extension is a workspace package named `albedo_ext_<dir>` for its
directory:

- **Tools.** `browser`, `checklist`, `colab`, `cua`, `exa`, `files`, `git`,
  `hooks`, `instructions`, `jj`, `remote`, `searxng`, `view`, and `worktrees`.
- **Model providers.** `acp`,
  [`albedo_proxy`](../extensions/albedo_proxy/README.md), `anthropic_api`,
  `bedrock`, `claude`, `codex`, `github_copilot`, `google_ai_studio`, `mistral`,
  `models`, `openai`, `opencode_go`, `opencode_zen`, `perplexity`, `stencil`,
  and `vertex`.
- **Features.** `agents`, `artifacts`, `ask`, `commands`,
  [`direnv`](../extensions/direnv/README.md), `discord`,
  [`honcho`](../extensions/honcho/README.md), `imagegen`, `links`,
  [`macos_messages`](../extensions/macos_messages/README.md), `mail`,
  [`mbx`](../extensions/mbx/README.md), `mcp`, `memory`,
  [`nix`](../extensions/nix/README.md), `notes`, `paperclips`, `personas`,
  `photon`, `proxy`, [`questions`](questions.md),
  [`rex`](../extensions/rex/README.md), `run`, `schedule`, `skills`, `warm`,
  `web_search`, `webhooks`, and `work`.
- **Compaction extensions.** `lcm`, `persistent_agent`, `rolling`, and
  `snapcompact`.

Of the extension code, albedo's `src/` keeps only the
[extension registry](../apps/albedo/src/albedo/assembly/composition/extensions.gleam).
Each extension package depends on `albedo_sdk` and on the general packages,
provider wire packages, shared libraries, and Hex packages its modules import,
and on no other extension (see
[extensions](extensions.md#sdk-imports-and-native-bindings)). Its top module,
such as
[`albedo_ext_checklist`](../extensions/checklist/src/albedo_ext_checklist.gleam),
exports the constructors the registry installs.

Every extension uses its package's module prefix. For example,
`extensions/checklist/src/albedo_ext_checklist/ledger.gleam` defines
`albedo_ext_checklist/ledger`, compiled as `albedo_ext_checklist@ledger`. Each
rename updates the boot and ready lists, probes, and lint paths while preserving
constructor tags, field order, arity, and preloads. Run the
[persisted-term checks](migrations.md#persisted-terms) without re-recording
fixtures. An extension's Erlang binding is the exception. Any extension Erlang
binding sits at the top of its package's `src/` under `albedo_ext_<dir>_ffi`, so
it cannot collide with another application's module, and the
[boot manifest](../apps/albedo/src/albedo/lifecycle/albedo_boot_manifest.erl)
lists that atom if boot loads it.

An extension package that serves HTTP routes, such as `webhooks`, `links`, or
`artifacts`, depends on the patched mist under `vendor/` for the request and
response types, as albedo and `albedo_sdk` do.

An extension package reads no files of its own by path. The Python modules its
plugins name stay in the kernel's `python/albedo_plugins`, and the helper
scripts it runs (such as the hooks extension's `albedo_hook_command.py`) stay in
albedo's `python/`. The host serves both trees through
[host resources](runtime.md#host-resources), regardless of which application
holds the calling code.

Extension tests live in either the package or the daemon suite depending on what
they require:

- A unit test that needs no albedo module runs in the package's own `test/`,
  such as the hooks extension's `configured` cases, Colab's account choice, the
  providers' wire, stream, and catalog tests, MCP's catalogue, connector, URL,
  and parameter-header tests, memory's receipt test, the imagegen admission
  lifecycle, and persistent-agent's consolidation plan, along with the Erlang
  fixtures only they use.
- A test that starts a store with core's table operations, installs host
  resources, imports several extensions, uses albedo's shared test helpers or
  end-to-end fixtures, or writes under albedo's home stays in albedo's `test/`,
  such as `worktree_vcs_test` for `git` and `jj`, the sign-in, rotation, and
  Bedrock profile tests, the MCP client and ownership tests (which start
  `e2e/fake_mcp_server.py`), memory's snapshot test, and snapcompact's tests
  (which render frames through host resources).

### AWS packages

Two packages implement AWS protocols for the Bedrock extension:

- [`aws_sigv4`](../packages/aws_sigv4/src/aws_sigv4.gleam) implements AWS
  Signature Version 4 for services other than S3. `sign` takes a `Request`,
  `Credentials`, a region, a service, and the signing time, and returns the
  headers to send. The Bedrock extension signs through
  [`wire.signed_headers`](../extensions/bedrock/src/albedo_ext_bedrock/wire.gleam),
  which adds Bedrock's signed `content-type`.
- [`aws_event_stream`](../packages/aws_event_stream/src/aws_event_stream.gleam)
  is the bounded incremental decoder for `application/vnd.amazon.eventstream`.
  `feed` and `finish` return a typed `FrameError`, and `describe` formats it as
  text. The Bedrock Converse stream decodes through it in
  [`converse_http.gleam`](../extensions/bedrock/src/albedo_ext_bedrock/converse_http.gleam).

## Dependency direction

Albedo depends on packages, and a package never imports albedo. The compiler
enforces this rule because a path dependency compiles with only its own declared
dependencies, so an import of a root-owned module fails to build. Gleam warns
when a package imports a package it reaches only through another one, and the
package check builds with warnings as errors, so each package declares every
package it imports.

### Layers

Albedo's Gleam code is layered. A layer may depend only on the layers below it,
lowest first:

1. General packages, such as `albedo_bytes`, `albedo_http`, and `aws_sigv4`.
   They know nothing of albedo's contracts.
2. Packages that hold albedo's contracts for extensions, including the SDK and
   the model and provider protocol packages it builds on.
3. Extension packages, each named `albedo_ext_<dir>` for its directory, and the
   libraries several extensions share. An extension may depend on a shared
   library, never on another extension.
4. Albedo itself, the application in `apps/albedo` that contains the daemon, the
   kernel, the runtime, and the
   [extension registry](../apps/albedo/src/albedo/assembly/composition/extensions.gleam)
   installing every extension. Albedo may depend on every package. The registry
   imports each extension through its top module `albedo_ext_<dir>`, which is
   the module an extension package is named after and exports the directory's
   constructors.

Today `albedo_sdk`, `albedo_model`, `albedo_model_stream`, and the provider wire
packages `albedo_openai`, `albedo_anthropic`, and `albedo_gemini` sit in the
second layer. The shared libraries `albedo_models_dev`, `albedo_lcm`,
`albedo_questions`, and `albedo_rolling` along with the
[extension packages](#current-packages) sit in the third, and every other
package sits in the first. [`albedo_wire`](../packages/albedo_wire/gleam.toml)
has no runtime dependencies on other workspace packages. The generated code can
serve both the daemon and extensions that expose Albedo HTTP routes.

The compiler holds the SDK below albedo because importing an albedo module from
the SDK fails to build. The compiler and the checks below enforce the same
layers for every extension package, and the lint tracks extensions by module
path ([code in workspace packages](gleam-lint.md#code-in-workspace-packages)).

### Enforcement

`test/packages.sh check` refuses declarations that would break the dependency
direction:

- A package that depends on albedo, by name or by a path to `apps/albedo`.
- A package that depends on an extension package named `albedo_ext_*` (only
  albedo may depend on extensions, so extensions cannot depend on each other
  either).
- A path dependency outside `packages/`, `extensions/`, and `vendor/`.
- A cycle among workspace packages.
- A direct library dependency in the daemon's `[dependencies]` from `packages/`
  with no corresponding Gleam import under `apps/albedo/src/`. The dependency
  would ship even with all extensions omitted.
- An extension package that albedo's `gleam.toml` does not name as a path
  dependency, or that the
  [extension registry](../apps/albedo/src/albedo/assembly/composition/extensions.gleam)
  does not import.

The remaining direction rules are lint rules.
[`albedo_package_external`](gleam-lint.md#package-bindings) restricts a
package's Erlang bindings to OTP, its own `.erl`, and reviewed Hex natives,
while the strict extension binding rule refuses OTP too.
[`albedo_core_extension_import`](gleam-lint.md#extension-boundary-review) allows
only the registry to import extension top modules and forbids internal imports
and extension-native bindings from core, including the registry.

A package may depend on another workspace package with a path dependency such as
`albedo_protect = { path = "../albedo_protect" }`. The dependency graph has no
cycles:

```
albedo_protect      (none)
albedo_env          (none)
albedo_clock     -> albedo_protect
albedo_bytes     -> albedo_protect
albedo_process   -> albedo_protect, albedo_clock, albedo_bytes
albedo_ports     -> albedo_protect, albedo_clock, albedo_env, albedo_bytes
albedo_file      -> albedo_protect, albedo_process, albedo_bytes
albedo_json      -> albedo_protect, albedo_bytes
albedo_sqlite    -> albedo_clock, albedo_env, albedo_process
albedo_image        (none)
albedo_web       -> albedo_bytes
albedo_http      -> albedo_protect, albedo_clock, albedo_bytes, albedo_env
albedo_sse       -> albedo_bytes
albedo_oauth     -> albedo_clock, albedo_bytes
albedo_jwt       -> albedo_protect
albedo_property  -> albedo_clock, albedo_env, albedo_protect
albedo_wire         (none)
aws_sigv4           (none)
aws_event_stream    (none)
albedo_model     -> albedo_http, albedo_json, albedo_process, albedo_protect
albedo_model_stream -> albedo_clock, albedo_http, albedo_model
albedo_local_models -> albedo_bytes, albedo_file, albedo_http
albedo_openai    -> albedo_bytes, albedo_http, albedo_json, albedo_model,
                    albedo_model_stream, albedo_sse
albedo_anthropic -> albedo_json, albedo_model, albedo_model_stream
albedo_gemini    -> albedo_json, albedo_model, albedo_model_stream
albedo_sdk       -> albedo_bytes, albedo_clock, albedo_env, albedo_file,
                    albedo_http, albedo_image, albedo_json, albedo_model,
                    albedo_model_stream, albedo_oauth, albedo_openai,
                    albedo_ports, albedo_process, albedo_protect,
                    albedo_sqlite, albedo_web, mist
albedo_models_dev -> albedo_bytes, albedo_file, albedo_model, albedo_process,
                    albedo_protect, albedo_sdk
albedo_lcm       -> albedo_clock, albedo_model, albedo_process, albedo_sdk,
                    albedo_sqlite
albedo_rolling   -> albedo_model, albedo_sdk, albedo_sqlite
albedo_questions -> albedo_bytes, albedo_clock, albedo_sdk, albedo_sqlite
albedo_ext_<dir> -> albedo_sdk, and the general packages, provider packages
                    and shared libraries its gleam.toml names
albedo           -> every package above except albedo_local_models
```

The shared libraries have these users:

```
albedo_models_dev <- albedo_ext_models and the provider extensions
                     anthropic_api, bedrock, claude, codex,
                     github_copilot, google_ai_studio, mistral, openai,
                     opencode_go, opencode_zen and perplexity
albedo_lcm        <- albedo_ext_lcm, albedo_ext_persistent_agent
albedo_rolling    <- albedo_ext_rolling, albedo_ext_snapcompact
albedo_questions  <- albedo_ext_questions, albedo_ext_discord
```

A package below the SDK cannot call it, and no package can call albedo's own
modules. Pass what the package needs as a parameter (such as the signing time or
the function that sends a device flow's requests), depend on another workspace
package, or keep a small helper inside the package. For example,
`aws_event_stream` keeps its own small `compact` and UTF-8 check rather than
depending on `albedo_bytes`, so an AWS client carries no albedo helpers with it.

Prefer Gleam. A direct `@external` to an OTP function such as `erlang:crc32` or
`binary:copy` is acceptable, and adding an `.erl` file is reserved for what
Gleam cannot express. A package binds only OTP and its own Erlang modules, never
another package's Erlang or a compiled Gleam name such as
`albedo_process@registry` (import the Gleam module instead). A Hex dependency's
Erlang module, such as `esqlite3` under sqlight, needs an
[allow-list entry](gleam-lint.md#package-bindings) and a direct dependency on
that Hex package. Use only Hex packages that albedo already depends on, and add
none without the maintainers' agreement.

Keep the public API shaped for an outside caller. Return typed errors rather
than strings, and keep albedo policy, such as Bedrock's signed content type, in
the albedo module that calls the package. A package does not read albedo's
environment variables directly. Instead, albedo reads `ALBEDO_TEST_TIME_SCALE`
and passes the scale to `albedo_clock.set_scale`, and
[`network_context.transport`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam)
reads `ALBEDO_PROVIDER_TIMEOUT_MS` into the budget cap it passes to
[`albedo_model_stream/http`](../packages/albedo_model_stream/src/albedo_model_stream/http.gleam),
which shortens the budgets it passes to `albedo_http`.

## How albedo consumes a package

The root [gleam.toml](../apps/albedo/gleam.toml) names each package as a path
dependency, as it does the patched copy under `vendor/`. `gleam deps download`
records it in the root [manifest.toml](../apps/albedo/manifest.toml) with
`source = "local"`. Gleam compiles the package into the root `build/` and
recompiles it when its source changes.

The erlang-shipment, the test snapshot from
[test/snapshot-daemon.sh](../test/snapshot-daemon.sh), and the code-path
snapshot in [`boot_code`](../apps/albedo/src/albedo/lifecycle/boot_code.gleam)
each include every application on the code path, so a package's application
ships and loads with no extra step.

A package's modules keep their own names on the VM. The module `aws_sigv4` is
the atom `aws_sigv4`, and `albedo_bytes/scalars` is `albedo_bytes@scalars`, not
`albedo@...`. Erlang has one module namespace, so every module, Erlang binding,
and registered process name a package adds must not collide with any other in
the release.

Keep them all under the package's name. For instance, a package's Erlang binding
takes a name such as `albedo_protect_ffi`, because the Gleam module
`albedo_protect` owns the atom `albedo_protect`, and its registered owners take
names such as `albedo_process_lock`. The buffered client binds httpc from Gleam
and adds no Erlang module.

The
[boot manifest](../apps/albedo/src/albedo/lifecycle/albedo_boot_manifest.erl)
names the ready and first-turn modules as literal atoms. Update it when a module
moves or changes name. [The recorder](../test/manual/record_boot_modules.py)
collects the names from both protocols and writes the manifest. The preload
fallback also discovers installed modules from the code path.

The [build identity](../docs/daemon-lifecycle.md#build-identity) covers every
application in the compiled runtime output, including workspace libraries,
extensions, and third-party dependencies. Rebuild after a package edit so the
CLI offers the existing restart flow when the running daemon has older code. An
unchanged build keeps the daemon and its sessions warm.

A sealed build's extension cache uses the same digest as the build identity. It
holds functions from the SDK's and other packages' modules, so `seal_build` keys
it on `applications_digest` (the `ebin` and `priv` trees of every application in
the sealed output) and writes that key to `.extensions-key` beside albedo's
`.build-digest-v2`, after writing the cache. A cache whose key does not match is
skipped, so a seal after a package-only change never boots from an earlier
seal's cache.

The daemon reads the cache after
[`boot_code`](../apps/albedo/src/albedo/lifecycle/boot_code.gleam) points the
code path at its copies under `code-cache`, so the copy of albedo's application
carries the cache and its key with its beams. A build in a pinned Nix store path
is not copied and reads them in place. See
[persisted terms](migrations.md#persisted-terms).

Gleam keeps the `.beam` of a module deleted from albedo's `src/`, and lists it
in `albedo.app`. A module that moves into a package with its name kept therefore
leaves a stale copy in `build/dev/erlang/albedo/ebin`, which comes ahead of the
package's copy on a checkout's code path whenever Gleam orders it that way. The
daemon then calls functions the old module never had. For example, when
`albedo_http` moved, every session crashed on
`undefined function albedo_http:options/0` while its clients showed it
preparing.

[apps/albedo/priv/bin/albedo-build](../apps/albedo/priv/bin/albedo-build) builds
the checkout and rebuilds albedo's application itself when another application
builds one of its modules. Both the
[checkout launcher](../apps/albedo/priv/bin/albedo-daemon) and
[test/snapshot-daemon.sh](../test/snapshot-daemon.sh) build through it, so a
daemon started from a checkout, the gate, or the end-to-end harness never loads
a stale copy. Build through `albedo-build` in any new launcher instead of
calling `gleam build`. Because bare `gleam run` or `gleam test` invocations do
not go through it, run `gleam clean` once after pulling such a move before using
either command.

## Nix

[flake.nix](../flake.nix) uses the pinned `import-tree` input to discover only
`package.nix` modules under `apps/`, `packages/`, `extensions/`, `tools/`, and
`python/`. The [kernel module](../python/package.nix) builds the locked Python
environment from the project in its own directory. Each Gleam module sits beside
its project's `gleam.toml` and calls
[mkGleamPackage](../nix/lib/mkGleamPackage.nix). That helper reads the package
name from `gleam.toml` unless the module supplies a compatible output name.
[nix/lib/default.nix](../nix/lib/default.nix) supplies the shared builder
through flake-parts and gathers each project's outputs and Rebar plugins.

[workspace.nix](../nix/lib/workspace.nix) builds each library and extension on
its own manifest with warnings as errors, checks formatting, runs the package
tests when a `test/` directory exists, and installs its `ebin` and
`package-interface.json`. Its source is rooted at the repository and unpacked at
the package's own directory, including the package's own files and the
`gleam.toml`, `src`, and `priv` of each locked path dependency at its manifest
path so relative workspace and vendored paths resolve as they do in a checkout.

Each module exposes `packages.<name>` and `checks.<name>`, so
`nix build .#aws_sigv4` builds one package and `nix flake check` tests all of
them. `packages.<name>.library` exposes the production-only library for
standalone builds, such as `nix build .#albedo_sdk.library`.

A package's check compiles only the package itself, with its dependencies as
explicit inputs:

- `workspace-hex`, also exposed as a package and a check, compiles every Hex
  package the daemon manifest locks once, in a scratch project that requires
  each at its locked version. A package's check copies in the ones its manifest
  locks at the daemon's version and checksum. Any other compiles from source in
  the check, so a mismatch costs time rather than correctness.
- Each path dependency, whether a workspace package or a copy under `vendor/`,
  has a library derivation named `albedo-gleam-lib-<name>`, whose `src` is
  compiled alone with `gleam compile-package --no-dev` against the libraries of
  its own dependencies. It never reads tests, so a change to a package's tests
  rebuilds only that package's check, while a change to its `src` rebuilds every
  dependent. A single lazy attribute set memoizes these derivations by canonical
  repository-relative path for every project in a system, keeping dependency
  derivations and compiler inputs as explicit inputs to each library.

The [SQLite module](../packages/albedo_sqlite/package.nix) supplies the `pc`
plugin to the shared Rebar toolchain, which the NIF build of esqlite (under
sqlight) loads, so a package may depend on sqlight as `albedo_sqlite` does.
Rebar3 Hex packages such as mist's `hpack_erl` build offline the same way.
`albedo_sdk` depends on the patched mist under `vendor/`, so its check proves
that a vendored path dependency builds.

The [daemon shipment](../apps/albedo/shipment.nix) compiles the daemon against
the production library outputs of the selected extension packages, with the
`extensions` package argument defaulting to the bundled extensions. The selected
extensions and the daemon's runtime dependencies supply the shipment's compiled
applications and resources. For local path dependencies, the shipment resolves
runtime requirements from each dependency's `gleam.toml` instead of the stale
`requirements` list in the root manifest, and `postFixup` starts the `albedo`
OTP application before sealing so missing runtime applications fail the build.
See the [package override](../docs/home-manager.md#build-with-extra-extensions).

Declare a bundled extension's Python modules, helpers and private assets in
`runtime.files` in its `package.nix`. List a shared helper under each owner. The
[daemon package](../apps/albedo/package.nix) includes the union of the selected
owners' files. Nix evaluation fails if no bundled extension claims a `.py` file
under `python/albedo_plugins/`, except the root `__init__.py`. Use
[`runtime.bin`](../extensions/browser/package.nix) for programs on the daemon's
search path and [`runtime.env`](../extensions/photon/package.nix) for
environment variables. Keep extension libraries in their callers' runtime
dependencies. Put direct imports used only by daemon tests in the daemon's
development dependencies. Disabling an installed extension for one session only
changes which plugins the kernel sets up. See
[session composition](extensions.md#session-composition).

The workspace package checks and
[the lint and Marmot shipments](../nix/lib/gleam-tool-shipment.nix) use
[gleam-deps.nix](../nix/packages/gleam-deps.nix) to stage locked Hex packages
for offline builds. Each tool shipment builds from its package manifest, project
file, and `src`. Marmot also takes its dependency patch as an input and ships
with Gleam on its runtime path.

A flake sees only files that git tracks. Add a new package's files to git before
building it with Nix.

## Checks

[test/packages.sh](../test/packages.sh) checks every package by running
[test/packages.py](../test/packages.py), and naming packages after the mode runs
only those packages. [test/quick.sh](../test/quick.sh) runs `check` mode, which
runs the static checks below, a format check, and a build of each package with
warnings as errors. [test.sh](../test.sh) runs `test` mode, running the tests of
each package that has a `test/` directory alongside `gleam test`. `nix fmt`
formats packages like the rest of the tree.

The static checks run before any build:

- The [flake](../flake.nix) discovers projects by `package.nix`. The check
  reports missing modules for Gleam projects directly under `apps/`, `tools/`,
  `packages/` and `extensions/`. It does not evaluate the module.
- A package's manifest locks what its `gleam.toml` asks for, and each locked Hex
  version meets every requirement the package and its path dependencies declare.
  A path dependency's own requirements come from its `gleam.toml`. Because Gleam
  does not rewrite a path dependency's `requirements` list in a manifest when
  that dependency changes, those lists can be stale (as several in the root
  manifest are), and the check never reads them.
- Every Hex package in a package's production closure is locked by the root
  manifest at the same version and checksum, so a package is checked against
  what albedo ships. A Hex package used only by tests may differ unless the root
  locks it too. A path dependency that the root also locks must resolve to the
  same directory.
- The [dependency direction](#dependency-direction) rules hold.

`test/packages.sh sync <name>` re-locks a refused manifest through
`gleam deps download`, starting from the daemon's packages and requirements
together with the package's own. Gleam keeps the daemon's version of everything
the package shares with albedo and resolves only what is new. That command
requires the Hex API. Do not edit a manifest by hand.

Builds run in dependency order, several at once, each in the package's own
`build/`. One run at a time holds a package's `build/`, under a lock on
`build/.packages.lock`, from staging its dependencies until its tests finish.
Because the static checks have compared every manifest with every `gleam.toml`,
the script marks each path dependency's configuration as current so `gleam` does
not resolve versions again over the Hex API.

A dependency's compiled artefacts are reused from `build/package-artefacts/` at
the root only under a key over its source checksum, the keys of its own
dependency closure, the build mode, the platform, and the toolchain (the store
paths and versions of `gleam`, `erl`, `rebar3`, and `cc`, plus every `ERL_*`,
`REBAR_*`, `NIX_CFLAGS*`, `NIX_LDFLAGS*`, `CC`, `CXX`, `CFLAGS`, `CXXFLAGS`,
`CPPFLAGS`, and `LDFLAGS` variable that changes compiler output).

Gleam builds a path dependency from the path its manifest locks, so the check
refuses a manifest whose locked path differs from the path its `gleam.toml`
declares. The package under check is never seeded. Its own artefacts stay in its
`build/` only while every dependency it compiled against keeps its key, and are
deleted otherwise.

A workspace package's cached artefact is compiled from its `src` alone with
`gleam compile-package --no-dev`, so no dependency's tests are copied. Hex and
vendored artefacts are taken from the first build that compiled them as
dependencies. A cached package owns its `priv/` directory, including when the
compiler created it as a link to the source. Copies share extents where the
filesystem allows, and are never hard links, because `gleam` rewrites what it
compiles in place. Entries unused for two weeks and every entry from another
toolchain are deleted.

The default [lint profile](gleam-lint.md) includes `apps/albedo`, `packages/`,
and `extensions/`, and excludes each package's `build/`. glinter's rules apply
to packages, and albedo's own rules find code by module path in albedo's `src/`
and each package's `src/`, so a module moved into a package with its name kept
is checked as before (see
[code in workspace packages](gleam-lint.md#code-in-workspace-packages)).

The layering rules for albedo's core and extensions apply to the modules they
name wherever those live. The clock, text scalar, text decision, and token
estimate rules read every package, so packages must read clocks through
`albedo_clock`, cut text through `albedo_bytes/scalars`, decide on typed values,
and take token estimates from their owner.

The
[process-wide registration checks](gleam-lint.md#process-wide-registration-checks)
read each package's `src/` too, so a package's registered names and persistent
terms are reviewed like the SDK's. `albedo_package_external` restricts each
package's `@external` bindings to OTP, its own Erlang, and the Hex natives its
[allow-list](gleam-lint.md#package-bindings) names. The extension boundary rules
treat a workspace package as a declared dependency. An extension may import its
Gleam API, and `albedo_extension_external` still refuses an extension's
`@external` binding to its Erlang modules.

## Add a package

The steps below use a library under `packages/`. For an extension, use
`extensions/<name>` and package name `albedo_ext_<name>`. Its dependencies on
libraries use `../../packages/<library>`, and the daemon depends on it through
`../../extensions/<name>`. The module and test namespace remains
`albedo_ext_<name>`.

1. Create `packages/<name>/` with a `gleam.toml` that sets `name`, `version`,
   `description`, `licences`, `gleam`, and `target = "erlang"`. Name another
   workspace package it needs as `<other> = { path = "../<other>" }`. Add
   `src/<name>.gleam`, `test/<name>_test.gleam` with a `gleeunit` `main`, and a
   `.gitignore` holding `/build`. Add a colocated `package.nix` following
   [albedo_protect](../packages/albedo_protect/package.nix), with the project's
   repository-relative path as its `gleamProjects` key. Keep package-specific
   overrides in that module.
2. Add `<name> = { path = "../../packages/<name>" }` to `apps/albedo/gleam.toml`
   and run `gleam deps download` in `apps/albedo`, so albedo locks whatever the
   package needs.
3. In `nix develop`, run `test/packages.sh sync <name>` to write the package's
   `manifest.toml` from albedo's lock. A plain `gleam deps download` in the
   package directory locks the newest versions, which the check refuses where
   albedo ships others. Do not edit a manifest by hand.
4. Move the albedo modules and their unit tests. Update callers to the package's
   API and delete the old modules.
5. Search `priv/*.txt`, tests, and lint fixtures for the old module atoms and
   paths, and update them. File paths also name moved code in
   [e2e/areas.toml](../e2e/areas.toml), whose first matching rule wins, in the
   [registration allow-list](../tools/lint/src/albedo_lint/registrations.gleam),
   and in wiki links.
6. Add the files to git, then run `nix build .#<name>`,
   `test/packages.sh check`, and the gate.

The shared Nix builder and gate need no edit for a new package. If the package
participates in workspace imports, assign its tier in
[`package_layers.gleam`](../tools/lint/src/albedo_lint/rules/architecture/package_layers.gleam).

## Naming and licence

Name a package for what it implements, in snake case, not for albedo, such as
`aws_sigv4` rather than `albedo_bedrock_sigv4`. Its top-level module takes the
same name. A package of general helpers whose plain name would be too broad for
one module namespace, such as `clock` or `bytes`, takes the `albedo_` prefix.
Check Hex for the name before anyone publishes a package.

Packages carry the repository's `AGPL-3.0-only` licence in `licences` for now.
The Nix derivation reads its `meta.license` from that field. Relicensing a
package is the maintainers' decision.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Gleam checks](gleam-lint.md)
- [Test execution](testing.md)
- [Release](release.md)
- [Extensions](extensions.md)
