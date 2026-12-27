# Documentation

Start with the [project README](../README.md) for installation and basic usage.

## Use Albedo

Start with these guides to install Albedo, connect clients and integrations, and
configure workspaces:

- [Install](install.md) walks through Nix and source builds, then the first run.
- [Mesh](mesh.md) links trusted computers, visits kernels and keeps recovery
  copies.
- [Web client](web.md) explains how to open the canvas in a browser and reach it
  from your other devices.
- [iMessage](../extensions/photon/guide.md) explains how to text a session
  through Photon.
- [Discord](../extensions/discord/guide.md) covers connecting a Discord bot,
  configuring channels and mentions, and managing DM requests.
- [Webhooks](../extensions/webhooks/guide.md) explains how to accept signed HTTP
  webhooks, verify signatures, and rotate secrets.
- [Skills and instructions](skills.md) covers writing `SKILL.md` skills, loading
  `AGENTS.md` instructions, and running `/skill` commands.
- [MCP servers](../extensions/mcp/guide.md) covers configuring stdio and HTTP
  MCP servers, environment references, and OAuth.
- [Agents, worktrees, and workflows](agents-and-worktrees.md) explains how to
  run agents in parallel, isolate `jj` and `git` checkouts, share `/work`, and
  schedule prompts.
- [Model tools](model-tools.md) lists tool schemas, Python binding instructions,
  and model-callable commands by extension.
- [Artifacts](../extensions/artifacts/guide.md) covers building versioned
  interactive HTML apps beside chat.
- [Remote kernels](remote-kernels.md) explains how to run an agent's commands
  and files on another machine over SSH while Albedo stays on yours.
- [Remote, Colab, browser, and desktop](tools-and-environments.md) covers
  working on SSH hosts, Colab GPUs, web pages, and desktop apps.

## Operate the daemon

Use these pages to run and manage the daemon:

- [Daemon attachment and local startup](daemon-lifecycle.md) covers discovery,
  startup, restarts, and login services.
- [Reading Albedo metrics](metrics.md) covers Prometheus setup, interpreting
  delays and failures, quota pressure, usage and caching.
- [Manage Albedo with home-manager](home-manager.md) covers declarative
  installation and user services.

## Contribute to Albedo

Read these pages before changing Albedo or adding an extension:

- [Repository instructions](../AGENTS.md) covers tools, tests, UI review, and
  the contribution workflow.
- [Change Albedo](../robot-docs/contributing.md) documents ownership, lifecycle,
  storage, and provider rules.
- [Robot documentation](../robot-docs/README.md) indexes subsystem behavior and
  links to its implementation.
- [Write an extension](extensions.md) walks through a Gleam example with tables,
  a Python binding, a command, a hook, moves, and cleanup, plus settings, host
  routes, and resource ownership.
- [Extension API reference](extension-api.md) explains the public SDK functions
  and how to build the generated signature and type reference.

## Develop API clients

These references define the HTTP API and client behavior:

- [OpenAPI contract](openapi.yaml) defines request, response, and stream shapes.
- [HTTP API behavior](http-api-design.md) covers shared HTTP rules, settings,
  history, discovery, and runtime changes.
- [Session lifecycle and recovery](http-sessions.md) covers creation, durable
  input, cancellation, shell commands, and side questions.
- [HTTP streams and recovery](http-streams.md) covers session replay, reset,
  progress, collection invalidation, and overflow.
- [Extension HTTP behavior](http-extensions.md) covers workspace scope,
  permissions, notifications, and one-time secrets.
- [API architecture](http-api-architecture.md) documents state ownership and
  persistence boundaries.
- [Change the HTTP API](contributing-api.md) covers contract ownership,
  implementation rules, and validation.
- [Client API ownership](client-api.md) covers named operations, typed results,
  and transport recovery.

## Read the generated API reference

Run `python3 scripts/api-reference.py` from the repository root, then open
`docs/api-reference.html` in a browser. The
[generator](../scripts/api-reference.py) embeds the current contract and pins
the Scalar version. Viewing the page requires JavaScript and access to its CDN.
The generated HTML is ignored by Git.

Use these pages alongside the generated Scalar reference:

- [HTTP workflows](http-api-workflows.md) shows how to create, submit, watch,
  edit, and recover sessions.
- Generated Markdown references cover the [client](api-client.gen.md) API, the
  [extension](api-extension.gen.md) API,
  [transfer](api-internal-transfer.gen.md), and the
  [pairing process](api-internal-companion.gen.md) API.
