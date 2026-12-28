# ACP agents (`albedo_ext_acp`)

`"acp"` ([`extension.gleam`](src/albedo_ext_acp/extension.gleam), on by default)
is the provider for saved profiles whose turns an external coding agent runs.
The agent is any program that speaks the Agent Client Protocol over its stdio,
such as Google's `agy acp`. The agent keeps its own sign-in, so the extension
holds no credential and has no sign-in of its own. The daemon asks an agent that
is not signed in to sign the person in
([signing in](../../robot-docs/acp-client.md#signing-in)).

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"acp"`),
  `ProfileModelPlugin`, `AgentPlugin`

A profile names its agent in the `agent` object that
[SDK profile decoding](../../packages/albedo_sdk/src/albedo_sdk/profiles.gleam)
validates. See
[agent launch](../../robot-docs/settings.md#agent-launch-on-a-profile) for its
fields and [agent profiles](../../robot-docs/models.md#agent-profiles) for
models and efforts.

- `AgentPlugin` answers with
  [`launch.from_profile`](src/albedo_ext_acp/launch.gleam). It finds the first
  item of `command` with `albedo_ports.find_executable` and reads each
  `{"env": "VAR"}` reference from the daemon's environment. A profile without an
  `agent` object, a program that is not found, and a reference to an unset
  variable are errors that name what is missing.
- If the saved profiles cannot be read, model resolution reports the error. The
  catalog reports no listing or lookup until the profiles can be read.
- The catalog lists the `agent.models` of every saved `acp` profile, the ids a
  person wrote by hand. Most profiles list none, since the clients ask the agent
  instead ([asking the agent](../../robot-docs/models.md#asking-the-agent)).
  `ModelCatalog.list` receives the extension and an endpoint, not a profile, so
  two `acp` profiles for different agents list each other's ids. A lookup
  answers only for an id an `acp` profile lists or has as its `model`, with the
  efforts below and no limits. Both read `config.json` in `settings.home()`. A
  caller that names a profile, such as the model picker, gets what that
  profile's agent reported instead, which the daemon keeps
  ([agent profiles](../../robot-docs/models.md#what-the-agent-reported)).
- `ProfileModelPlugin` accepts `low`, `medium`, `high`, and `xhigh` for every
  model, the values of `agy acp`'s `thought_level` option.
- `ModelProviderPlugin` resolves an upstream whose `stream` fails with
  `types.Unsupported`. No turn reaches it. It answers the callers that read a
  session's upstream outside a turn when the profile names no `fallback`, such
  as clip admission, which reads its image limits. Those name Gemini's clip
  types for a `gemini-` model on a profile whose `flavor` is `antigravity`, the
  one pairing where clips were seen to reach the model, and no clip type
  otherwise. The lookup says such a model reads audio and video, since the
  runtime keeps only the clip types a model's catalog entry reads.

The agent client itself lives in the daemon. See the
[ACP client](../../robot-docs/acp-client.md) for how a turn reaches the agent,
who owns its process, and what it is sent.
