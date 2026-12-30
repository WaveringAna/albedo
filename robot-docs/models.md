# Models catalog

The models extension supplies model metadata to the harness. Provider extensions
can also supply model lists and metadata. Authentication and profile selection
are described in [model authentication](auth.md).

## Cache

The
[models extension](../extensions/models/src/albedo_ext_models/extension.gleam)
declares the catalog's settings, model catalog and key environment, and the
shared library
[`albedo_models_dev`](../packages/albedo_models_dev/src/albedo_models_dev.gleam)
implements them, so provider extensions call the same catalogue
([shared extension libraries](extensions.md#shared-extension-libraries)). It
stores the catalog as `models.json` in the Albedo home. Its default URL is
`https://models.dev/api.json`, and its default refresh interval is 24 hours. A
refresh runs in the background when the cache is missing or old. A failed fetch
keeps the previous cache. `refreshHours` set to zero disables that automatic
fetch. An explicit reload reports fetch errors. A background refresh and an
explicit reload share one claim per cache path. A reload reports when a refresh
already holds the claim. Catalog fetches follow allowed redirects and refuse an
HTTPS-to-HTTP downgrade.

The typed
[catalog projection](../packages/albedo_models_dev/src/albedo_models_dev/catalog.gleam)
decodes provider and model metadata and trims fetched catalogs to the fields
lookup uses. The
[catalog cache](../packages/albedo_models_dev/src/albedo_models_dev/catalog_cache.gleam)
owns isolated parsing, the persisted index, and publication of the provider and
model maps together. It parses each file revision once, defining a revision by
the file's size and modification time from
[`albedo_file/revision`](../packages/albedo_file/src/albedo_file/revision.gleam).
One caller parses a revision while others wait on the catalog's
[`albedo_file`](../packages/albedo_file/src/albedo_file.gleam) path lock, and
[`albedo_process/pinned`](../packages/albedo_process/src/albedo_process/pinned.gleam)
shares the maps without copying them.

The index is saved beside the catalog as `models.json.index` in version 4. A
version 3 index from an earlier daemon is still read, and the next parse writes
version 4. Fetches run through
[`sdk/cached_fetch`](../packages/albedo_sdk/src/albedo_sdk/cached_fetch.gleam),
and the
[catalogue module](../packages/albedo_models_dev/src/albedo_models_dev.gleam)
bounds fetched catalogs at 32 MiB and serves lookups and listings from those
maps. Legacy untrimmed files are rewritten on first parse while preserving their
modification time. The catalog is external data, not a guarantee of a provider's
current offerings.

## Lookup

[`catalog.select`](../packages/albedo_models_dev/src/albedo_models_dev/catalog.gleam)
uses the endpoint host to select a provider when possible, and `chatgpt.com`
selects the OpenAI catalog identity. Without an attributed match, it uses the
smallest known context limit, reports an output limit only when known limits
agree, and intersects reported modalities and efforts. `select_provider` instead
requires the named provider.

[`extension.model_info`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
asks the catalog of the provider extension that serves the model first, then the
other enabled catalogs in load order, so a generic catalog never responds for a
model its provider describes. It calls `extension.with_model_facts` to apply
matching `context`, `reasoning`, and `modalities` entries of the
[model facts](model-facts.md) to each catalog answer, or to create a model entry
when no catalog matches ([context windows](model-facts.md#context-windows),
[reasoning efforts](model-facts.md#reasoning-efforts),
[input modalities](model-facts.md#input-modalities)). Every lookup names that
provider, including the model picker, `/compact-at`, and `runtime.upstream`,
which keeps its answer on the upstream as `model_info`. Compaction weighs that
bound answer and the upstream's image limits and does not look the model up
again.

Providers declare count, file, thread, cache and media support when constructing
[rotating routes](../packages/albedo_sdk/src/albedo_sdk/rotation.gleam). The
[host](../apps/albedo/src/albedo/runtime/request/route.gleam) chooses the model
limits.
[`extension.bind_model`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
applies the same readable input to streaming and counting. It declines to count
requests carrying clips, and fills an output limit only on streams that need
one.

When a provider serves another catalog's entry,
[`extension.served_model`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
sets the request ID, serving provider, endpoint and credential names together.
`albedo_models_dev.with_fallback` fills in facts a provider leaves unstated. A
lower picture limit from either the wire or the model facts wins. A limit of
zero excludes pictures, not audio or video. An absent limit does not exclude
pictures.

When a model is missing, the
[catalogue lookup](../packages/albedo_models_dev/src/albedo_models_dev.gleam)
can infer low, medium, and high reasoning efforts from certain model names. That
fallback does not supply catalog limits. When no catalog matches, a matching
model fact can still supply the default context window. Without either source,
the window stays unknown unless the user sets a compaction window.

## Display names

[`ModelInfo`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) carries an
optional `display_name` separately from the request's model ID. The
[model resource](../apps/albedo/src/albedo/http/configuration/http_resources.gleam)
returns it as `label`, falling back to the ID for absent or blank names. Names
are presentation only, and clients send the original ID when selecting or
invoking a model.

The terminal and web pickers normally shorten an ID to the part after its last
`/`. For an Albedo proxy, they keep the host profile in front of the name or
short ID. For example, `lab/accounts/fireworks/models/foo` becomes `lab/foo`.
This also applies to profiles that point at the same endpoint as a configured
Albedo proxy. If two IDs in a list still share a short form, the picker keeps
the full IDs. Each client formats the names locally
([`format.go`](../cli/internal/tui/screens/pickers/model/format.go),
[`modelEffort.ts`](../web/src/lib/ui/modelEffort.ts)).

The Codex and Claude catalogs retain upstream `display_name`. The models.dev
projection keeps each model's `name` through trimming and index reloads.
Unattributed lookup uses a name only when the reported nonempty names agree.
Older caches without names still work.

## What a provider can do

Every field of `ModelProvider` but its name is optional, and an extension whose
profiles chat starts from `extension.chat_provider`. `resolve` runs a session.
`embed` turns texts into vectors, told whether they are queries or documents,
and `attend` scores lines against a question
([`sdk/retrieval`](../packages/albedo_sdk/src/albedo_sdk/retrieval.gleam)).
[Ask](../extensions/ask/README.md) chooses which profiles do those two.

A provider without `resolve` cannot chat, and neither can a profile saved with
`"chat": false`, such as an `openai` one for an embedding server.
`extension.chats` asks both. Those profiles are left out of agents' models, the
proxy's list and both clients' pickers, which read `chat` on the profile.
`extension.upstream` refuses them, and so does a settings change that would make
one the default. A profile whose extension is not installed still counts as
chatting, so its error says what is missing.

## Tiers

A provider extension can offer routing or service tiers for a model through
`ModelProvider.tiers` in
[`albedo_sdk/extension`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).
The callback answers `Tiers(list, default, source)` with each offered tier's id,
label, and optional detail, `TiersUnavailable(reason)` for a provider or model
without tiers, or `TiersUnknown(reason)` when the list cannot be read. The
extension decides what a tier means on the wire: the
[nexus extension](../extensions/nexus/README.md) maps a Fireworks router tier to
a router model id, while other providers can map one onto a service tier or
speed field.

A session stores `tier` as an optional tier id; `None` follows the provider's
default, and `default`, `reset`, and `off` clear it. The
[model resource](../apps/albedo/src/albedo/http/configuration/http_resources.gleam)
exposes it on the session and its configuration. `GET /sessions/{id}/tier`
answers the current choice with the extension's support;
`PATCH /sessions/{id}/configuration` sets or clears it. Setting a tier requires
the extension to list it, and a model or profile switch clears it unless the
change names one. The runtime checks the chosen tier again per request and
refuses a tier the extension no longer offers. An agent names one for a session
it starts or switches ([agents](agent-sessions.md#starting-agents)). `/tier`
reads or sets it; the terminal header shows the tier and the web model picker
draws a tier menu beside reasoning. Fast mode remains a separate session toggle.
The [nexus extension](../extensions/nexus/README.md) reads its Fireworks key
from the nexus CLI when the profile names none, and signs in by running the
CLI's paste-code flow, which replaces the machine's key with a fresh one. A
profile signed in that way follows the CLI's current key, so it keeps working
when the CLI rotates it.

## Changes during a turn

A turn that runs keeps its model, effort and tier until its next provider
request.
[`session_switch`](../apps/albedo/src/albedo/session/routing/session_switch.gleam)
holds one queued change per session, saved on `sessions` (`pending_switch_*`) so
a restart applies it. Three callers add to it:

- a parent's [`child.switch`](agent-sessions.md#relationships-and-operations);
- the session's own model, through `commands.effort(level)` and
  `commands.tier(id)`. `/model` and `/fast` stay with the user;
- a person's `PATCH /sessions/{id}/configuration` that names nothing but
  `effort` and `tier`. A patch that also changes the model is still refused with
  `session_busy`.

Each field keeps who asked for it. The last choice of a field wins, choices of
different fields apply together, and choosing the current value takes a queued
choice back. A change is checked when it is queued and again when it applies,
and a refusal then reaches everyone who asked. The session snapshot reports the
queue as `pending_switch`, and a note in the transcript says who made each
change once it applies. A profile an external agent runs reads its settings as a
turn opens, so its effort and tier change when the turn ends.

Changing effort can drop the provider's cached prefix. In one request ledger,
the median cached share of the next request fell from 0.99 to 0.13 on Claude (3
changes) and from 0.98 to 0 on Gemini (9 changes). It holds no such sample for
GPT models, and does not record tiers.

## Reasoning defaults

[`ModelInfo`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) stores
supported reasoning levels and the optional `default_effort` separately, both as
`types.Effort`. Each catalog reads its provider's names into that type at its
own edge and leaves out any name Albedo has no level for. An ordered list of
supported levels does not establish a provider default. The
[model resource](../apps/albedo/src/albedo/http/configuration/http_resources.gleam)
exposes both facts to clients, and a null default means that Albedo does not
know the level.

The [Codex catalog](../extensions/codex/src/albedo_ext_codex/catalog.gleam)
retains the backend's `default_reasoning_level` as `default_effort` in its
cache, accepting that default only when it is a supported requestable level. Old
caches without the field remain readable. The model's `ModelInfo` does not use
that field (see the Albedo default below). Other catalogs can leave the default
unknown rather than guess from the model name or effort order.

The [runtime resolver](../apps/albedo/src/albedo/runtime.gleam) converts saved
reasoning choices before constructing the provider context:

- `inherit` follows the profile's explicit effort when configured, or otherwise
  follows the model default.
- `default` follows the model default even when the profile specifies a level.
- A supported level such as `high` is an explicit override.

The Claude and Codex catalogs replace the provider's default with Albedo's
default, which is `high` or the nearest level the model takes, from
[`extension.albedo_default_effort`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).
They report it with `default_effort_source` set to `albedo`
(`extension.with_albedo_default`), while provider-advertised defaults use
`provider`. A model listing no levels keeps its default unknown.

A known model default becomes the request's effort. An unknown default omits the
effort control so the provider decides. The reserved choices do not reach
provider request encoders. Catalog reads remain local and do not send inference
requests. Clients must preserve the choice across model switches rather than
replace it with their own preferred level.

## Request effort

A request carries a typed effort from
[`types.Effort`](../packages/albedo_model/src/albedo_model.gleam) (`none`,
`minimal`, `low`, `medium`, `high`, `xhigh`, or `max`), or no effort at all.
Saved session and profile choices stay strings (`inherit`, `default`, or a level
name). Session configuration, child and peer creation, profile settings, and the
proxy parse a level name with `types.parse_effort` when it arrives and refuse
any value it does not name. `runtime.resolve_effort` turns the saved choice into
the turn's effort by reading the profile, the model's levels, and the catalog,
leaving the decision to the pure `runtime.decide_effort` (which reads those only
when the choice needs them).

A provider sends the requested effort when the model takes it, and otherwise
applies its own rule using what its catalog knows about the model. Nothing
outside the provider reads a model's effort list to choose a request's effort:

- Claude, Codex, the OpenAI-compatible provider, GitHub Copilot, OpenCode Go,
  OpenCode Zen, Mistral, Perplexity, and Bedrock Messages apply
  `extension.with_model_facts` to their catalog entry and pass the result to
  `extension.within_listed_efforts`. That helper selects the highest listed
  level below the requested one, or else the lowest above it, never stepping
  down to `none`, and sends no effort for a model listed without efforts or not
  listed at all (`types.nearest_effort`).
- Bedrock Converse applies the same rule to its verified levels, and sends no
  reasoning fields for a model without a verified mapping.
- The Anthropic gateway applies it to `thinking.supported_efforts`.
- Vertex and Google AI Studio map every level onto a budgeted Gemini model's
  budgets (with `none` and `minimal` turning thinking off where the model allows
  it) and to the nearest named level for a model that takes levels. A model
  absent from the shared Gemini table gets no thinking control.

A summarizer request of its own (`loop.separate`, including LCM leaves and
merges, persistent-agent consolidation, and rolling and rewind summaries) asks
for `medium`. Replayed summaries and the persistent-agent memory request keep
the turn's effort because they read the turn's cached prefix. A generated title
asks for `none`, which a provider sends as the lowest level the model takes. The
request ledger records the effort a request asked for.

New sessions save `inherit` when effort is omitted or null, or `default` when
the model does not offer the profile's saved level. Existing saved levels remain
explicit overrides. Existing null choices retain their legacy omission behavior,
and Codex's legacy null choice still sends `medium` to match its earlier
encoder. See [session settings](settings.md#session-configuration-and-catalog)
for the persistence and validation owners.

The clients annotate the actual default level in their reasoning menus. They
show a provider-default entry only when its level is unknown, and display the
effective level separately from its source (the profile, the model default, or
an Albedo fallback). When a profile overrides effort, a separate advanced action
switches between that profile and the model default.

Choosing a model in the terminal or web client, from a picker or as `/model x`,
also makes it the default: the client saves the model on its profile and makes
that profile the one new sessions start on. Other open sessions keep their
model. Reasoning selections affect only the current session, because sessions
that follow the profile would change with it, and saving them on the profile
requires a separate explicit action. Do not expose `inherit` and `default` as
competing effort levels. See the [terminal controls](tui.md#reasoning-controls)
and [web controls](web.md#reasoning-controls).

## Profile effort and replay rules

A provider extension can override catalog facts for its own saved profiles
through `ProfileModelPlugin`. Core asks the installed extension that the profile
names, enabled or not:

- [`runtime.profile_effort_override`](../apps/albedo/src/albedo/runtime.gleam)
  uses its `efforts` in place of the catalog's list. The model resource and
  session effort validation both read it.
- [`session_configure`](../apps/albedo/src/albedo/session/routing/session_configure.gleam)
  calls its `replay` with the latest projected history before it queues or
  applies a model switch.

The
[Bedrock extension](../extensions/bedrock/src/albedo_ext_bedrock/extension.gleam)
is the only contributor. A saved Converse profile returns its verified effort
controls, and `Some([])` for an unknown model. A Messages profile keeps the
catalog's efforts, while any other or unreadable `api` value returns `Some([])`.
A Converse profile refuses a switch when history holds native blocks that only
their origin model can replay. See the
[contract](plugins.md#provider-account-and-profile-contributions).

## Removed provider extensions

Albedo no longer has the `antigravity` extension, which reached Google's Cloud
Code endpoint with the Antigravity IDE's own sign-in. Google acts against that
sign-in outside the IDE. Gemini through Google's own program is an
[agent profile](#agent-profiles) for `agy acp`.

Nothing a home saved for the extension is deleted or rewritten:

- A profile that names it stays in `config.json`, and its sign-ins stay in
  `creds.json` under `google-antigravity`. The `providers` settings list the
  profile as saved, and it does not block edits to other profiles
  ([profile renames and deletions](settings.md#profile-renames-and-deletions)).
- A session on such a profile loads and shows its transcript. A turn is refused
  with its inputs kept, as for a missing provider, with the notice of
  [`removed.notice`](../apps/albedo/src/albedo/assembly/composition/removed.gleam):
  what the profile names, why it is gone, and how to add an agent profile.
  Choosing another profile for the session lets it go on.
- The table `antigravity_request_state` and the extension's saved settings stay
  where they are. Nothing reads them, and deleting a session no longer deletes
  its row there.
- The `network` settings still accept a `services.antigravity` row, which routes
  nothing.

## Agent profiles

A saved profile of the [`acp` extension](../extensions/acp/README.md) names an
external agent in its [`agent` object](settings.md#agent-launch-on-a-profile).
An agent reports its models and options in the options of a conversation, so the
daemon learns them when a turn opens one and when it
[asks the agent](#asking-the-agent) without a turn. Two sources answer for a
profile.

### What the agent reported

[`offers`](../apps/albedo/src/albedo/agent/acp_client/offers.gleam) keeps what
an agent told a profile it offers: the choices of its `model` option, and the
choices of its `thought_level` option under the model the conversation was on at
the time. The [keeper](acp-client.md#the-agents-process) hands each
`configOptions` it reads to `Spec.offered` before it sets anything, so a turn
whose model the agent refuses still learns the list. `session_agent` records it
with `offers.record`, and so does [`enquiry.ask`](#asking-the-agent).

The record is one file per profile, `<home>/acp/models/<profile>.json`:

- It survives a restart, so the picker lists the agent's models before the next
  conversation opens.
- It is a file of its own per profile, so two sessions that learn about
  different profiles never overwrite each other. A profile name is a valid file
  name as it stands.
- It holds the profile's `agent.command`. A profile whose command changed reads
  as having learned nothing, since another command is another agent.
- A renamed profile starts over, and a deleted one leaves its file behind.

[`session_provider`](../apps/albedo/src/albedo/session/history/session_provider.gleam)
holds the two readers. Both answer `None` for a profile no installed extension
runs through an agent.

- `agent_offers` answers the recorded offers, or the profile's `agent.models`
  with no levels when nothing is recorded. It starts no agent.
  [`child_models`](../apps/albedo/src/albedo/session/registry/child_models.gleam)
  uses it, so a child or a switched session takes the profile's `model` or an id
  the agent offers, and resolving a model across every profile starts no
  program.
- `asked_agent_offers` asks the agent first when nothing is recorded
  ([asking the agent](#asking-the-agent)), within `ask_wait_ms` (20 s) and
  without a sign-in, and falls back as `agent_offers` does. A listing,
  `GET /models?provider_profile=<name>`
  ([`http_resources.catalogue_models`](../apps/albedo/src/albedo/http/configuration/http_resources.gleam)),
  uses it, which the terminal `/model` picker and the web picker read. The same
  read about one model (`model=<id>`) is made often and uses `agent_offers`.
  Each model is named as the agent names it and carries no window, default
  effort or price, because another catalog's facts for the same id belong to
  another provider. Its efforts are the ones the profile accepts, cut to the
  levels the agent listed for that model (`offers.efforts`). A model the agent
  listed no levels for keeps all of them.

A recorded offer is kept until a newer report replaces it, so `/reload` (and
`/reload models`) asks every agent profile again
(`session_provider.reask_agents`), one after another, each within `ask_wait_ms`
and without a sign-in. An agent that fails or does not answer keeps its previous
record, and the reload's notice names it as `agent <profile>`.

`agent.models` is optional and written by hand. Nothing asks a person for it. It
is what a picker lists while the agent cannot be asked: its program is missing,
it is not signed in, or it did not answer in time.

A thought level the agent names that is not one of Albedo's efforts cannot be
chosen.

### Asking the agent

[`enquiry.ask`](../apps/albedo/src/albedo/agent/acp_client/enquiry.gleam) learns
what an agent offers without a turn:

1. It starts a [keeper](acp-client.md#the-agents-process) of its own and opens a
   scratch conversation (`keeper.scratch`) in `<home>/acp/enquiries`, with no
   MCP server and no setting. The launch is the profile's, resolved by its
   extension as for a turn, without the `--agent` definition a turn of an
   `antigravity` profile adds. So an enquiry writes nothing under `~/.gemini`.
2. The keeper hands the conversation's options to `offers.record`.
3. It has the agent close the conversation (`keeper.dismiss`) and ends the agent
   (`keeper.end`), which answers once the program was killed.

An agent that has no `model` option answers with no models. A setup form then
has the person type the id of a model the agent runs, and a picker lists the
profile's `agent.models`.

No prompt is sent, so no model request is made and no `provider_requests` row is
written. `agy` 1.5.30 answers in about two seconds. `agy` keeps the empty
conversation in its own store, as it keeps every closed one.

A caller chooses whether an agent that is not signed in is
[asked to sign the person in](acp-client.md#signing-in). A model picker's read
passes `sign_in.ByHand`, so a read never opens a browser.

A setup form asks through `/agent-enquiries/{profile}`
([`http_agent_enquiries`](../apps/albedo/src/albedo/http/connections/http_agent_enquiries.gleam),
[behavior](../docs/http-api-design.md#agent-enquiries)):

- `settings.profile_with_agent` builds the profile as the form's `agent` patch
  would save it, without saving.
- `enquiry.begin` asks in a process of its own and keeps how far it got in the
  ETS table `albedo_acp_client_enquiries`, by home and profile name: `Asking`,
  `SigningIn`, `Answered`, `Failed` or `Cancelled`. It signs in through the
  agent. A second `begin` for the same agent joins a running enquiry, and
  `most_running` (4) bounds how many agents run at once.
- `enquiry.cancel` kills the asking process. Its keeper ends with it and takes
  the agent, and with the agent a sign-in it waits for.
- What the agent answered is recorded under the name the form used. A profile
  saved under another name is asked again by its first model list.

A launch that cannot be resolved, such as a program that is not found, is a
`Failed` enquiry with the reason a turn would give, so a form shows one kind of
failure.

### What the extension answers

The [extension](../extensions/acp/src/albedo_ext_acp/extension.gleam) answers
callers that name no profile:

- **Model list.** The catalog lists the `agent.models` of every saved `acp`
  profile, each id once, in profile order. `ModelCatalog.list` receives an
  extension and an endpoint, not a profile, so profiles for different agents
  list each other's ids there. A profile without `models` adds nothing.
- **Model ids.**
  [`session_configure`](../apps/albedo/src/albedo/session/routing/session_configure.gleam)
  does not check a session's model against a list, so a session on an agent
  profile accepts any id.
- **Model facts.** The catalog answers a lookup at no endpoint for an id that an
  `acp` profile lists or has as its `model`. The answer holds the efforts below
  and no window, output limit, modalities or default effort, because those
  belong to the agent. A provider's own catalog is asked first, and the
  extension is registered after every other catalog, so it never answers ahead
  of a catalog that knows the model.
- **Efforts.** Its `ProfileModelPlugin` accepts `low`, `medium`, `high`, and
  `xhigh` for every model on an `acp` profile. They are the values of the
  `thought_level` option of `agy acp`.

[`session_provider.configured_agent`](../apps/albedo/src/albedo/session/history/session_provider.gleam)
resolves the agent of a session from its saved profile. It returns `Ok(None)`
for an ordinary provider profile, and otherwise an `AgentChoice`:

- The executable's path, its arguments, and its environment with references read
  come from the extension's `AgentPlugin`, with the profile's `mode` and
  `flavor`. [`runtime.agent_launch`](../apps/albedo/src/albedo/runtime.gleam)
  asks only the extensions the session enables, so a session that disables `acp`
  gets `Ok(None)` and then the usual provider error.
- A [shared agent](acp-client.md#shared-agents) instead gets a proxy target from
  `AgentProxyPlugin`. Its local profile keeps the proxy key and address. The
  remote profile supplies the program. Such a selection has no fallback.
- `model` is the session's model, without the proxy's agent prefix if present.
- `effort` is the session's effort as `runtime.decide_effort` resolves it with
  no catalog default, moved to the nearest level the profile accepts
  (`types.nearest_effort`). An agent's default level is its own, so an `inherit`
  or `default` choice resolves to none whatever another catalog says of the same
  model id. Its `types.effort_name` is the value of the agent's `thought_level`
  option. `None` keeps the agent's own level.
- `command` is the profile's `agent.command` as saved, which `offers` keeps
  beside what the agent reported.
- `fallback` is the decoded profile that `agent.fallback` names. It must be a
  usable saved profile whose extension contributes no `AgentPlugin`.

An error names what is missing: the profile's `agent` object, the program, an
unset environment variable, or a usable fallback. A turn asks for the choice
before it commits its inputs and runs through the agent when there is one. See
the [ACP client](acp-client.md).

`session_provider.route` answers where the session's requests outside a turn go:
the fallback profile with its own model, or, without one, the extension's
upstream, whose `stream` returns `types.Unsupported`.

## Model lists

[`model_lists`](../packages/albedo_sdk/src/albedo_sdk/model_lists.gleam) exposes
`ids`, `refetch`, `saved`, and `ready` for provider-specific lists.
`ModelCatalog.list` receives the runtime's key environment as its third
argument. A remote listing that discovers an environment key passes it on, and
other catalogs ignore it. Its cache stores lists separately from the general
catalog, in the `albedo_model_lists` registry table and
`$ALBEDO_HOME/model-lists`, and applies success and failure expiry periods. The
host asks the resolved provider's catalog for its listing before that provider
resolves a request, and runs a remote one through `model_lists`. A session
started from a saved profile therefore still resolves against the facts the last
fetch wrote, without opening the model picker: its first request fetches the
list once when nothing is saved, waits as a listing does, and keeps the
catalog's fallback when that fetch fails. The registry uses the cache file path
as its key, so different homes do not share a list or its in-flight fetch.
Consumers must handle a missing or unavailable list. Explicit refetches join a
fetch already running for the same entry. The
[proxy](../extensions/proxy/README.md) uses one saved-profile snapshot to list
models, choose endpoints, and resolve profile efforts. Bedrock reads its API
mode from the decoded profile supplied by the runtime.

A catalog that accepts more ids than a picker should show wraps its listing in
`Shown`, whose `choices` picks the shown ids from the listed ones and the ids a
caller keeps visible. `extension.provider_model_choices` reads those for the
picker, `agents.models` and a first sign-in's profile. `provider_model_names`,
which switching models, transfer checks and tiers read, still returns every
listed id. Both read the same cached fetch.

### Custom Anthropic, Google AI Studio, and OpenAI-compatible lists

The custom `anthropic-api` provider keeps its model list and credentials
separate from Claude’s. It reads `/models` from the configured API root and
skips models whose listed outputs exclude text. Claude models (including
prefixed aliases) use the Anthropic catalog and thinking policy. For other
models, the endpoint’s input modalities, efforts and limits override catalog
defaults. Requests keep the selected ID. See
[custom Anthropic gateways](auth.md#custom-anthropic-gateways).

The
[`Google AI Studio catalog`](../extensions/google_ai_studio/src/albedo_ext_google_ai_studio/catalog.gleam)
lists `<API root>/models` with an endpoint-compatible API key and does not
follow redirects. It follows `nextPageToken` for up to five pages, failing the
fetch on a repeated token or continuation beyond the page limit. The catalog
keeps entries that list `generateContent` in `supportedGenerationMethods` and
returns sorted, unique IDs without the `models/` resource prefix. Model metadata
and the fallback list come from models.dev's `google` namespace, and a metadata
lookup without an endpoint falls back to the shared catalogs. Discovery does not
establish session affinity.

The
[discovery key policy](../extensions/google_ai_studio/src/albedo_ext_google_ai_studio/accounts.gleam)
uses environment keys only at Google's native API root. A custom endpoint needs
a key saved to that endpoint or an inline key on a matching profile. See the
[extension README](../extensions/google_ai_studio/README.md) for setup.

OpenAI-compatible lists share
[`model_lists.fetch`](../packages/albedo_sdk/src/albedo_sdk/model_lists.gleam),
which reads `<endpoint>/models` through `sdk/http` on the caller's route, and
[`catalog.ids`](../packages/albedo_openai/src/albedo_openai/catalog.gleam) for
sorted, unique IDs. Providers retain eligibility, credential precedence,
headers, timeouts, and HTTP status policy.

The generic
[OpenAI-compatible extension](../extensions/openai/src/albedo_ext_openai/extension.gleam)
also keeps the input modalities reported by each listed model (read by
[`catalog.input_modalities`](../packages/albedo_openai/src/albedo_openai/catalog.gleam))
in `openai-modalities-<hash>.json` per endpoint, and its catalog lookup combines
them with models.dev. `catalog.input_modalities` reads
`architecture.input_modalities` first, and otherwise reports `["text", "image"]`
when a row lists `"vision"` in `labels` (as Lemonade and Open WebUI emit). Rows
without either are left out so an absent field never reads as text-only. A model
that reports only text input gets its images projected out instead of sent to a
server that would refuse them. A model reads audio or video clips only when its
modalities list `audio` or `video` (see [audio and video input](media.md)). The
[proxy](../extensions/proxy/README.md) lists its `<profile>/<model>` entries in
the same shape, with the input modalities from its own cached catalog less those
the route's upstream or the proxy cannot carry, so another daemon reaching
Claude through the proxy still sends images, and sends audio only to a route
that takes it.

Each successful refresh replaces the saved input modalities for that endpoint,
while an omitted field falls back to the usual catalog lookup. The same file
keeps the context window and largest output a row states, reading the names
vLLM, OpenRouter, llama.cpp and similar compatible servers use (`meta.n_ctx`,
`max_model_len`, `context_length` and `limit.context` for the window;
`limit.output` and `top_provider.max_completion_tokens` for the output). A
stated window or output overrides models.dev's row, and a stated window is also
the ceiling `/raise-cap` uses, while a model fact's `context` entry and a
session's `compactAt` still win. Facts files from before these fields load with
them unstated. The extension's picker keeps a model that reports
`architecture.output_modalities` (read by `catalog.output_modalities`) when it
lists `text`, and hides one that does not. Only a listed model without that
field is judged by its ID's name. The
[ordinary HTTP client](../packages/albedo_sdk/src/albedo_sdk/http.gleam)
preserves response headers for conditional catalog requests. Mixed-credential
catalog reads do not establish model-session affinity.

The
[OpenCode Go catalog](../extensions/opencode_go/src/albedo_ext_opencode_go/catalog.gleam)
keeps the api its gateway's `/models` names for each model (the row's
`recommended_api`, or its only `api` key) in `opencode-go-routes-<hash>.json`
per endpoint. Each connection carries the answer for its endpoint, and the
[wire](../extensions/opencode_go/src/albedo_ext_opencode_go/wire.gleam) sends a
request on the route it names, and the clip types, frame rate, and cache marks
follow the same route. A model the saved list has not named, or whose api albedo
does not read, falls back to its name, which the
[extension README](../extensions/opencode_go/README.md) lists.

### GitHub Copilot and Codex lists

The
[GitHub Copilot catalog](../extensions/github_copilot/src/albedo_ext_github_copilot/catalog.gleam)
keeps the `supported_endpoints` of each model its `/models` fetch lists in
`github-copilot-endpoints-<hash>.json` per API endpoint. Each session's
connection carries them, and the
[wire](../extensions/github_copilot/src/albedo_ext_github_copilot/wire.gleam)
sends a model to Chat Completions, Responses, or Messages according to that
list. A model listed on several endpoints keeps the route its family usually
takes when that route is among them. Before a list is fetched, or for a model it
does not name, the family decides.

For the same endpoint, Copilot writes `github-copilot-facts-<hash>.json` holding
each row's window, output limit, and reasoning levels. Those facts override
models.dev (because the shared catalog lags the seat) and describe models that
models.dev lacks. A rejected model list preserves the previous facts and
endpoints. Without them, a model has no window to compact against, and a session
inheriting its profile's level is refused (clients report the model as not
accepted). Copilot ignores blank model IDs. When a hidden row and a selectable
row share an ID after trimming whitespace and folding case, only selectable rows
supply that model's facts and routes.

When the card's long-context price tier costs more than its default tier, the
facts file also carries the default tier's prompt budget. A session starts its
compaction window at that budget, which keeps an ordinary prompt under the
tier's limit. Compaction is a target rather than a hard prompt limit: Copilot
publishes no token count, and a prompt already larger than the budget is sent as
it is. The model's whole window remains the cap that `/raise-cap` can raise to.
A long-context tier with the same prices changes nothing.

Codex reads `codex-models.json` from the correctly encoded home path. If that
file is absent, it checks the legacy path that treated UTF-8 bytes as Unicode
codepoints and validates the cache before copying its bytes to the canonical
path. An unreadable canonical file does not trigger the fallback. The
[Codex catalog](../extensions/codex/src/albedo_ext_codex/catalog.gleam) owns
this migration.

Codex's cache keeps one list per ChatGPT account, keyed by the backend's account
ID, and retains the list of an account that signed out. Codex offers only models
of accounts saved in `creds.json`, so signing the last one out empties the list
and [removes the setup](auth.md#accounts) that offered it. A lookup still reads
every cached list for a session already on one of those models.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Model authentication](auth.md)
- [Model facts](model-facts.md)
- [Compaction](compaction.md)
- [Image generation](../extensions/imagegen/README.md) for driver selection and
  image model settings
