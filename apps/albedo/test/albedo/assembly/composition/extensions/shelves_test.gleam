import albedo/assembly/composition/extensions
import albedo/assembly/composition/shelves
import albedo_sdk/extension
import gleam/list
import gleam/option.{Some}

const explicit_shelves = ["memory", "reach", "channels"]

const all_shelves = ["memory", "reach", "channels", "providers", "builtins"]

pub fn built_in_extensions_map_to_shelves_test() -> Nil {
  let declared = extensions.declared().extensions
  assert declared != []
  list.each(declared, fn(item) {
    let plugins = plugin_kinds(item)
    let shelf = shelves.shelf(item.name, plugins)
    assert list.contains(all_shelves, shelf)
    assert shelves.title(item) != ""
    let provider =
      list.contains(plugins, "model_provider")
      || list.contains(plugins, "models")
    case provider, shelf == "builtins" {
      True, _ -> {
        assert shelf == "providers"
      }
      False, True -> {
        assert shelves.shelf(item.name, []) == "builtins"
        let assert Some(line) = shelves.summary(item.name)
        assert line != ""
      }
      False, False -> {
        assert list.contains(explicit_shelves, shelf)
        case shelf {
          "memory" | "channels" -> {
            assert shelves.shelf(item.name, []) == shelf
            let assert Some(line) = shelves.summary(item.name)
            assert line != ""
          }
          _ -> Nil
        }
      }
    }
  })
  let assert Ok(honcho) =
    list.find(declared, fn(item) { item.name == "honcho" })
  let assert Ok(photon) =
    list.find(declared, fn(item) { item.name == "photon" })
  assert shelves.shelf(honcho.name, plugin_kinds(honcho)) == "memory"
  assert shelves.shelf(honcho.name, []) == "memory"
  assert shelves.shelf(photon.name, plugin_kinds(photon)) == "channels"
  assert shelves.shelf(photon.name, []) == "channels"
  let assert Some(_) = shelves.summary(honcho.name)
  let assert Some(_) = shelves.summary(photon.name)
  Nil
}

fn plugin_kinds(item: extension.Extension) -> List(String) {
  list.filter_map(item.plugins, fn(plugin) {
    case plugin {
      extension.CompactionPlugin(_) -> Ok("compaction")
      extension.NotesPlugin(_) -> Ok("notes")
      extension.ModelsPlugin(_) -> Ok("models")
      extension.ModelProviderPlugin(_) -> Ok("model_provider")
      _ -> Error(Nil)
    }
  })
}
