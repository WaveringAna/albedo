# Nix (`albedo_ext_nix`)

The [Nix extension](src/albedo_ext_nix.gleam) requires [run](../run/README.md)
and is
[enabled by default](../../apps/albedo/src/albedo/assembly/composition/extensions.gleam).
It adds instructions for the model and no new binding or command. Reload the
session after changing the selection.

## Nix jobs

The [plugin](../../python/albedo_plugins/nix/plugin.py) registers a `nix`
wrapper. If the job's `PATH` lacks `nix`, the plugin supplies two directories to
check in order, `/nix/var/nix/profiles/default/bin` and `~/.nix-profile/bin`.
Only the first directory with an executable `nix` joins the end of `PATH`. Set
`ALBEDO_PLAIN_NIX` to any nonempty value, including `0`, to run the next `nix`
on `PATH`.

The wrapper runs [albedo_nix.py](../../python/albedo_plugins/nix/albedo_nix.py)
with the kernel's Python. For supported flake commands in a jj workspace without
`.git`, it names the commit with a `git+file` reference. Nix reads tracked files
and avoids copying the whole checkout into the store.

Supported `nix develop -c` calls cache the development shell under
`$ALBEDO_HOME/cache/nix-develop`. The cache keeps explicit shell exports as
exact values and reapplies prefixes to the caller's own search paths. The
selected command shims stay first. When the shell sets compiler wrapper flags,
the plugin exports their fingerprint as `ALBEDO_NIX_ENV` for
[mbx](../mbx/README.md).

## Related pages

- [All topics](../../robot-docs/README.md)
- [Command shims](../../robot-docs/shims.md)
