# Robot documentation

This directory holds implementation references for models and engineers working
on Albedo. Core topic pages live here, while each extension documents its
contracts in `extensions/<ext>/README.md` and its user guide in
`extensions/<ext>/guide.md`.

[Change Albedo](contributing.md) collects project rules for ownership, runtime
helpers, lifecycle, storage, providers, and testing. For documentation changes,
follow [wiki authoring instructions](AGENTS.md) and
[repository agent instructions](../AGENTS.md).

## API and operator guides

- [HTTP API behavior](../docs/http-api-design.md): shared rules and links to
  session, stream, and extension contracts.
- [OpenAPI](../docs/openapi.yaml): exact routes, variants, fields, and bounds.
- [Change the HTTP API](../docs/contributing-api.md): contribution rules and
  validation.
- [Daemon lifecycle](../docs/daemon-lifecycle.md): attachment, local startup,
  and native services.
- [Home-manager](../docs/home-manager.md): declarative settings and service
  ownership.
- [Documentation index](../docs/readme.md): API, client, and operator guides.

## Runtime and sessions

- [Runtime](runtime.md): startup, preparation, tool calls, and kernel ownership.
- [Sessions](sessions.md): input, live output, cancellation, and history.
- [Operations](operations.md): durable admission, receipts, and recovery.
- [Inbox](inbox.md): every input a session reads, in order, and the queue.
- [Agents](agent-sessions.md): coordinator, family tables, and limits, paired
  with the [agents extension](../extensions/agents/README.md).
- [Prompt values](prompts.md): resolved instructions and bounded source
  metadata.
- [Personas](../extensions/personas/README.md): imported instructions, immutable
  revisions, and selection.
- [Workspaces](workspaces.md): locations, linked workspaces, and session moves.
- [Worktrees](worktrees.md): checkout providers and session attachments, paired
  with the [worktrees extension](../extensions/worktrees/README.md).
- [Settings](settings.md): configuration, preferences, and persistence.

## Kernel and tools

- [Model tools](../docs/model-tools.md): model-facing tool definitions and
  binding instructions by extension.
- [Kernel](kernel.md): Python execution, jobs, and kernel lifecycle.
- [Kernel state](kernel-state.md): saved variables and restoration.
- [Context](context.md): request inspection and accounting.
- [Compaction](compaction.md): projections, sizing, and retained history.
- [Files](../extensions/files/README.md): reading, editing, and searching files.
- [Artifacts](../extensions/artifacts/README.md): versioned content, previews,
  and client communication.
- [Browser view](browser-view.md): the kernel's Chrome streamed to the web
  client, and input driven from it.
- [Local models](../native/model/README.md): the runner for ONNX text
  classifiers on the CPU, and its protocol.
- [Trace export](../extensions/export/README.md): a redacted copy of a session,
  checked by a person before it is saved.
- [Image generation](../extensions/imagegen/README.md): drivers, references,
  output, and recovery.
- [Command shims](shims.md) for [Nix](../extensions/nix/README.md),
  [Cargo through mbx](../extensions/mbx/README.md), and
  [Rex](../extensions/rex/README.md) on job `PATH`.
- [Direnv](../extensions/direnv/README.md): workspace environment updates.

## Extensions and commands

- [Extensions](extensions.md): the harness base, installation, selection, and
  composition.
- [Write an extension](../docs/extensions.md): the checklist extension as a
  worked example.
- [Extension API reference](../docs/extension-api.md): function signatures,
  types, and SDK navigation.
- [Plugins](plugins.md): extension contribution contracts.
- [Commands](commands.md): command catalogs, invocation, and clients.
- [Hooks](hooks.md): model and Python call hooks, verdicts, and helpers.
- [Skills](../extensions/skills/README.md): discovery, activation, and resource
  reads.
- [MCP](../extensions/mcp/README.md): configured servers, editor servers, and
  Python calls.
- [Ask](../extensions/ask/README.md): which profiles score lines and embed text
- [Stencil](../extensions/stencil/README.md): profiles that score lines
- [Web search](../extensions/web_search/README.md): search bindings and provider
  selection.
- [Paperclips](../extensions/paperclips/README.md): model reports and user
  review.
- [Questions](questions.md): structured questions to the person or another
  agent, and the client docks that answer them.

## Providers and usage

- [Authentication](auth.md): provider credentials and sign-in.
- [Models](models.md): catalogs, model selection, and limits.
- [Audio and video input](media.md): clip formats, model support, and the
  request gate.
- [Provider requests](provider-requests.md): transport, recorded attempts, and
  usage.
- [Prometheus metrics](metrics.md): turn phases, model attempts, tools, kernels
  and runtime pressure.
- [Outbound proxies](network.md): direct or proxied outbound routes per service.
- [Proxy](../extensions/proxy/README.md): OpenAI-compatible Chat Completions
  endpoint, request translation and shared ACP agents.
- [Quota](quota.md): account readings and polling.
- [Usage feed](usage-feed.md): native provider requests and quota readings.
- [Stats and wrapped](stats.md): hourly activity counts, extension facts, and
  the yearly recap's snapshot and kaomoji.
- [Model facts](model-facts.md): the per-model facts table, layers, matching,
  and refresh.
- [Cache TTL](cache-ttl.md): prompt-cache policy data and lookup.
- [Cache warming](../extensions/warm/README.md): background requests and stop
  conditions.

## Clients and integrations

- [TUI](tui.md): terminal client state, views, and rendering.
- [Change a terminal screen](tui-contributing.md): shared components, keys,
  confirmations, and asynchronous requests.
- [Web client](web.md): browser state and the local web server.
- [Design system](design-system.md): the parts the web client builds with, the
  guide in `web/design` that shows them, and how to add one.
- [ACP](acp.md): editor attachment, prompts, output, and MCP overlays.
- [ACP client](acp-client.md): turns run by an external agent, its process,
  conversation, prompt, and system prompt.
- [Webhooks](../extensions/webhooks/README.md): signed intake and session
  delivery.
- [Honcho](../extensions/honcho/README.md): conversation sync and cross-session
  recall.
- [Photon iMessage](../extensions/photon/README.md): direct texts, replies, and
  recovery.
- [macOS Messages](../extensions/macos_messages/README.md): scoped local macOS
  Messages reading and sending.
- [Discord](../extensions/discord/README.md): bot configuration, messages, and
  delivery.
- [Computer use](../extensions/cua/README.md): the CUA binding, driver
  lifecycle, and Spaces.
- [Colab](../extensions/colab/README.md): runtime management and remote
  connections.

## Development and release

- [Test policy](writing-tests.md): test selection, tiers, and failure checks.
- [Testing](testing.md): test tiers, property seeds and budgets, cross-language
  contracts, discovery runs, concurrency, fixtures, and cleanup.
- [Gleam checks](gleam-lint.md): lint rules and review profiles.
- [Workspace packages](workspace-packages.md): Gleam libraries under `packages/`
  and extensions under `extensions/`, dependency direction, and additions.
- [Migrations](migrations.md): storage changes, startup order, and downgrade
  refusal.
- [Performance](perf.md): measurement commands, metrics, and gates.
- [Release](release.md): builds, packages, and smoke tests.
