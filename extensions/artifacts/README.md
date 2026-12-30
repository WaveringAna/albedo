# albedo_ext_artifacts

`albedo_ext_artifacts` stores versioned web pages in a daemon-wide gallery that
outlives individual sessions. The `artifacts` extension is enabled by default,
has no extension dependencies, declares `["invalidate"]`, and creates
`artifacts`, `artifact_versions`, `artifact_files`, `artifact_uploads`,
`artifact_state`, and `artifact_errors`. See the [user guide](guide.md).

- [`extension`](src/albedo_ext_artifacts.gleam) exports `extension()`.
- [`extension.gleam`](src/albedo_ext_artifacts/extension.gleam) registers the
  HTTP service, transfer adapter, session-scoped `artifacts` host route, and the
  [stats facts](../../robot-docs/stats.md#extension-facts) for artifacts and
  versions made.

## Model binding

[`artifacts.py`](../../python/bindings/session/albedo_plugins/artifacts.py)
exposes async `artifacts.create` and `update` (which accept `html`, `files`, or
`directory`), along with `list`, `get`, `read`, `state`, `errors`, and `url`.

- `create` and `update` require an entry file and reject HTML with root-relative
  `src` or `href` paths (`/` followed by non-`/`).
- Directory uploads skip `.git`, `.DS_Store`, `node_modules`, and `__pycache__`,
  and enforce 16 MiB per file (`FILE_LIMIT`) and 64 MiB per version
  (`VERSION_LIMIT`). They upload only content hashes missing on the daemon.
- Title-only updates rename the artifact without creating a new version.
- `artifacts.url(id)` requires a running `albedo web` process and returns a URL
  for a version or `latest`.

## Storage

[`ledger.gleam`](src/albedo_ext_artifacts/ledger.gleam) owns metadata, versions,
manifests, SHA-256 content blobs, page state, and recorded runtime errors.
[`rpc.gleam`](src/albedo_ext_artifacts/rpc.gleam) dispatches kernel calls.

- `missing` and `put` mark uploaded hashes in `artifact_uploads` before a
  version commits.
- `delete` removes files unreferenced by any version and unmarked within the
  last hour so concurrent saves are not collected mid-upload. The next `delete`
  collects abandoned uploads after their mark expires.

## Waiting for versions

[`waiting.gleam`](src/albedo_ext_artifacts/waiting.gleam) registers one-shot
wakeups in
[`albedo_process/subscriptions`](../../packages/albedo_process/src/albedo_process/subscriptions.gleam)
under the `"artifacts"` namespace before reading storage. If the version has not
advanced, latest-version reads wait up to 25 seconds and then re-read storage.
Saves and deletes publish only after the ledger transaction commits.

Subscribers monitor owner death, close explicitly on wake or timeout, and drain
wakes on `close`. Callers must bound concurrent waits because `subscriptions`
does not cap keys globally.

## Serving and isolation

[`service.gleam`](src/albedo_ext_artifacts/service.gleam) serves artifact files,
and [`frame.gleam`](src/albedo_ext_artifacts/frame.gleam) resolves files and
injects [`bridge.js`](../../apps/albedo/priv/artifacts/bridge.js) into HTML
before page scripts. Artifact pages run as untrusted code with network access
and no daemon access.

### Gateways and message rate limits

- **Message rate limit.** `albedo.send(text)` posts to chat as the user.
  [`PageHost`](../../web/src/lib/runtime/artifacts.svelte.ts) (beside chat) and
  [`message.go`](../../cli/internal/webui/message.go) (standalone tab
  `.albedo/message`) each enforce five messages per minute from
  [`artifact-message-limit.json`](../../test/fixtures/artifact-message-limit.json).
- **Local gateway (`albedo web`).**
  [`Server.ServeHTTP`](../../cli/internal/webui/server.go) proxies `/frame/`
  with a sandbox `Content-Security-Policy` giving each artifact an opaque
  origin.
- **Paired browser.** Static sites frame `/artifact-frame/` with `sandbox` and a
  per-path sandbox CSP
  ([static site headers](../../robot-docs/web.md#deploy-the-static-site)).
  [`shell.js`](../../web/artifact-frame/shell.js) (inlined with asm.js
  `es-module-lexer` by [`vite.config.ts`](../../web/vite.config.ts)) verifies an
  opaque `null` origin and captures clean built-in references before page
  scripts run. It then fetches files over a token-bound `MessageChannel` to
  [`serveFrame`](../../web/src/lib/artifact-frame.ts). The host starts the entry
  read while the shell loads. The shell defers ordinary image sources until it
  writes the document, so they do not block text and scripts. It checks for
  stalled trackpad scrolling inside the sandbox, where the canvas cannot see
  wheel events.
- **Artifact tabs.** [`ArtifactTab`](../../web/src/lib/ArtifactTab.svelte) opens
  and copies direct frame links for the gateway's own pages. Other links name
  the artifact, its peer when remote, and an optional pinned version. The
  [viewer](../../web/src/ArtifactPage.svelte) reads the key from the owner and
  uses the same sandbox and message limits as a window. Unpinned tabs wait for
  newer versions. The [paired viewer](../../web/src/lib/pairing/artifact.ts)
  uses the saved signer and peer directory without opening a workspace. Web
  Locks limit it to two tabs per signer and machine, leaving two of the
  [four connections](../../native/iroh/src/companion.rs) for the workspace and a
  relay move.

### Paired frame caps and request gate

- **Queue and blob caps.** `serveFrame` limits concurrent requests to 6, queued
  requests to 4,096 (8 MiB request body cap), and buffered replies to 64 MiB.
  `shell.js` caches up to 4,096 blob URLs (128 MiB) until `pagehide`. It
  rewrites markup attributes, dynamic attribute mutations, CSS `url()` and
  `@import` rules, static and string dynamic ES module imports, import maps,
  `fetch`, async `XHR`, nested `nest()` frames, and internal links.
- **Request gate.** `frameRequest` in
  [`artifact-frame.ts`](../../web/src/lib/artifact-frame.ts) allows only `GET`
  and `HEAD` requests under `/frame/{id}.{key}/` and `POST` requests to
  `.albedo/state` or `.albedo/errors`, rejecting dot segments, backslashes, and
  escaped separators. Paths containing `#`, `?`, or `%` map to `?name=...` on
  `/.albedo/file` (pinned by
  [`artifact-file-selectors.json`](../../test/fixtures/artifact-file-selectors.json))
  because [`albedo-iroh`](../../native/iroh/src/companion/routes.rs) rejects
  those characters in paths.
- **Saves.** `shell.js` hands `serveFrame` a page's body as bytes, so
  `serveFrame` labels each `.albedo/state` and `.albedo/errors` post
  `text/plain;charset=UTF-8`, as the bridge's string body is labelled under
  `albedo web`. The daemon reads a post with no `Content-Type` as text too, so a
  frame loaded before that label still saves, and answers any other type with
  `415`.
- **Asset queries.** A file address ignores its query, so `style.css?v=2` reads
  `style.css`. Only `.albedo/file` and `.albedo/version` read their query, and
  refuse unknown parameters. For replication, `.albedo/file?name=...&raw=true`
  returns the stored file as a download without the page bridge or state. Use a
  version number rather than `latest` to read one version consistently.
- **Unsupported in paired frames.** Paired frames do not support runtime
  relative `element.style` URLs, script-initiated navigation (`location`,
  `window.open`, form submits), sync `XHR`, computed `import(expr)`, late-added
  cyclic module graphs, folder-prefix import-map scopes, meaningful
  `import.meta.url`.

Manual verification helpers live in
[`probe.mjs`](../../test/manual/artifact-frame/probe.mjs) and
[`paired_test.py`](../../test/manual/artifact-frame/paired_test.py).

## Related pages

- [Artifact user guide](guide.md)
- [Web client](../../robot-docs/web.md)
- [Files extension](../files/README.md)
- [All robot docs](../../robot-docs/README.md)
