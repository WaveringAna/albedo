# mbx (`albedo_ext_mbx`)

The [mbx extension](src/albedo_ext_mbx.gleam) requires [run](../run/README.md)
and is
[enabled by default](../../apps/albedo/src/albedo/assembly/composition/extensions.gleam).
It adds instructions for the model and no new binding or command. Reload the
session after changing the selection.

## Cargo jobs

The [plugin](../../python/bindings/execution/albedo_plugins/mbx.py) registers a
`cargo` wrapper for jobs that can find `mbx` on `PATH`. The wrapper runs mbx in
Cargo shim mode so checkouts can share compiled work. Set `ALBEDO_NO_MBX` to any
nonempty value, including `0`, to run the next `cargo` on `PATH`.

The wrapper removes `SDKROOT` for the mbx process because `xcrun --sdk` expects
an SDK name. When the [Nix extension](../nix/README.md) sets `ALBEDO_NIX_ENV`,
the wrapper adds that fingerprint to `HOST_CFLAGS` and `HOST_CXXFLAGS`. This
keeps cached builds separate when the shell's compiler flags change. It also
unsets `CC` and `CXX` when they resolve to the same executables as `cc` and
`c++` so mbx can wrap them. It keeps custom compilers.

## Related pages

- [All topics](../../robot-docs/README.md)
- [Command shims](../../robot-docs/shims.md)
