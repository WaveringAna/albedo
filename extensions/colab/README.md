# albedo_ext_colab

`albedo_ext_colab` provisions and connects to Google Colab GPU and TPU runtimes
through the `remote` extension. The `colab` extension is off by default,
requires `["remote"]`, and declares no capabilities or tables.

- [`extension`](src/albedo_ext_colab.gleam) exports `extension()`.
- [`extension.gleam`](src/albedo_ext_colab/extension.gleam) contributes Google
  OAuth login and the `colab.account` host route.
- [`accounts.gleam`](src/albedo_ext_colab/accounts.gleam) returns the active
  account's email and access token to the kernel. An unreadable credential store
  returns a storage error. An empty store prompts the user to sign in.

## Python binding and validation

[`colab.py`](../../python/albedo_plugins/colab.py) provides `instances`,
`status`, `launch` (`gpu="T4"`, `tpu=None`, `mem="standard"`), `stop`,
`connect`, and Jupyter HTTP helpers (`runtime_status`, `contents`, `read`,
`pull`).

- Assignment payloads validate with private Pydantic v2 models in
  [`colab_models.py`](../../python/albedo_plugins/colab_models.py). `colab.py`
  imports that module on the first parse, so unused kernels avoid Pydantic's
  import cost. Validation messages can name the model classes, so keep their
  names.
- `endpoint` takes precedence over `id`, and `machineShape` takes precedence
  over `shape`. Integer enums normalize to strings (`variant` maps `0` to `CPU`,
  `1` to `GPU`, and `2` to `TPU`, while `shape` maps `0` to `standard` and `1`
  to `highmem`). Missing fields default to `GPU`, `standard`, and `active`, and
  unknown fields remain in `ColabInstance.raw`.
- Malformed payloads raise `ColabError` naming the field path without leaking
  submitted values or proxy tokens. Do not log raw payloads in error handlers.

## Connections, HTTP access, and routing

- `connect` registers an SSH alias that disables host-key checking and connects
  through `remote.connect` over Colab's websocket proxy using an SSH public key
  from `~/.ssh` or `ssh_key=`.
- An occupied runtime SSH session raises `ColabSshSessionError`.
- Before calling `stop`, recover needed files with `pull` over Jupyter HTTP
  (paths are relative to Jupyter's root, and `resume=True` works only for
  immutable files). `stop` unassigns the runtime and removes its alias,
  discarding runtime state.
- The `colab` [outbound route](../../robot-docs/network.md) applies to control,
  HTTP file access, and the SSH websocket bridge. Because the bridge runs in the
  kernel's environment, a remote kernel must be able to reach the proxy.

## Related pages

- [Remote extension](../remote/README.md)
- [Model authentication](../../robot-docs/auth.md)
- [The detached kernel](../../robot-docs/kernel.md)
- [All robot docs](../../robot-docs/README.md)
