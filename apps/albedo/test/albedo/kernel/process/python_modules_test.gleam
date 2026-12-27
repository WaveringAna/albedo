//// Every Python module an extension declares is a shipped plugin module.
//// Spares import the default extensions' modules before any session adopts
//// them (`selection.preload_modules`), so a declared name with no module
//// behind it fails every spare's startup, not only the sessions that enable
//// its extension.

import albedo/assembly/composition/extensions
import albedo/assembly/composition/selection
import albedo/kernel/commands/base
import albedo_file
import albedo_sdk/extension
import albedo_sdk/priv
import gleam/list
import gleam/result

pub fn declared_modules_are_shipped_test() -> Nil {
  let config = extensions.declared()
  let missing =
    [base.contribution(), ..config.extensions]
    |> list.flat_map(extension.declared)
    |> list.flat_map(extension.all_python_modules)
    |> list.append(selection.preload_modules(
      base.contribution(),
      config.extensions,
      config.default_enabled,
    ))
    |> list.unique
    |> list.filter(fn(name) { !shipped(name) })
  assert missing == []
}

fn shipped(name: String) -> Bool {
  case name {
    "hook" ->
      albedo_file.read(
        priv.path(["python", "runtime", "wire", "albedo_hook.py"]),
      )
      |> result.is_ok
    _ -> shipped_plugin(name)
  }
}

fn shipped_plugin(name: String) -> Bool {
  [
    ["python", "albedo_plugins"],
    ["python", "bindings", "session", "albedo_plugins"],
    ["python", "bindings", "execution", "albedo_plugins"],
    ["python", "bindings", "services", "albedo_plugins"],
  ]
  |> list.any(fn(root) {
    albedo_file.read(priv.path(list.append(root, [name <> ".py"])))
    |> result.lazy_or(fn() {
      albedo_file.read(priv.path(list.append(root, [name, "__init__.py"])))
    })
    |> result.is_ok
  })
}
