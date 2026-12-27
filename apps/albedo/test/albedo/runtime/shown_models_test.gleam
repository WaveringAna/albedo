import albedo/runtime
import albedo/session/registry/child_models
import albedo/support/scratch
import albedo_bytes/ids
import albedo_ext_nexus/tiers
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/key_environment
import albedo_sdk/session_info
import gleam/erlang/process
import gleam/list
import gleam/option.{None}

const standard = "accounts/fireworks/models/rune"

const ultrafast = "accounts/fireworks/routers/rune-ultrafast"

const flex = "accounts/fireworks/routers/kimi-flex"

const spot = "accounts/fireworks/routers/spot-kimi"

pub fn only_the_shown_paths_coalesce_a_listing_test() -> Nil {
  let wire = "shown-" <> ids.random_hex(8)
  let fetched = process.new_subject()
  let host_extension = fixture(wire, fetched)
  let assert Ok(host) =
    runtime.start_with_extensions(":memory:", [host_extension])
  let home = scratch.directory("shown-models-")
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"accountsVersion\":2,\"providers\":{\"routed\":{\"extension\":\""
        <> wire
        <> "\",\"model\":\""
        <> ultrafast
        <> "\",\"protocol\":\"chat_completions\"}}}",
    )

  assert runtime.model_names(host, wire, None)
    == [standard, ultrafast, flex, spot]
  assert runtime.model_choices(host, wire, None, []) == [standard, flex]
  assert runtime.model_choices(host, wire, None, [ultrafast])
    == [ultrafast, flex]
  assert list.map(runtime.listed_models(host, wire, None, []), fn(model) {
      model.id
    })
    == [standard, flex]
  assert extension.provider_model_choices(
      [host_extension],
      wire,
      None,
      key_environment.empty(),
      [],
    )
    == [standard, flex]

  let parent = info(home, ultrafast)
  assert child_models.available(host, home, parent)
    == ["routed/" <> ultrafast, "routed/" <> flex]
  let assert Ok(#(_, switched)) =
    child_models.resolve_switch(host, home, parent, "routed/" <> spot)
  assert switched == spot
  let assert Ok(#(_, switched)) =
    child_models.resolve_switch(host, home, parent, "routed/" <> standard)
  assert switched == standard

  assert process.receive(fetched, 0) == Ok(Nil)
  assert process.receive(fetched, 0) == Error(Nil)
  runtime.stop(host)
  scratch.cleanup(home)
}

/// Only the outermost picker choice applies to a wrapped listing, and only
/// where a picker asks. Routing still accepts every id the catalog holds.
pub fn a_nested_shown_listing_applies_its_outermost_choice_test() -> Nil {
  let inner =
    extension.Shown(extension.Local(["keep", "outer", "inner"]), fn(ids, _) {
      list.filter(ids, fn(id) { id != "inner" })
    })
  let nested =
    extension.Shown(inner, fn(ids, kept) {
      list.filter(ids, fn(id) { id != "outer" || list.contains(kept, id) })
    })
  assert extension.listed("nested", nested) == ["keep", "outer", "inner"]

  let wire = "nested-" <> ids.random_hex(8)
  let installed = [
    extension.Extension(
      wire,
      "a listing wrapped twice",
      [],
      [
        extension.ModelsPlugin(extension.ModelCatalog(
          fn(_, _) { None },
          fn(_, _, _) { nested },
          None,
        )),
        extension.ModelProviderPlugin(
          extension.chat_provider(wire, fn(_) { None }),
        ),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    ),
  ]
  let keys = key_environment.empty()
  let choices = extension.provider_model_choices(installed, wire, None, keys, _)
  assert extension.provider_model_names(installed, wire, None, keys)
    == ["keep", "outer", "inner"]
  assert choices([]) == ["keep", "inner"]
  assert choices(["outer"]) == ["keep", "outer", "inner"]
}

fn fixture(wire: String, fetched: process.Subject(Nil)) -> extension.Extension {
  let key = ids.random_hex(8)
  extension.Extension(
    wire,
    "a listing a picker shows coalesced",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        fn(_, _) { None },
        fn(provider, _, _) {
          case provider == wire {
            True ->
              extension.Shown(
                extension.Remote(
                  key,
                  fn() {
                    process.send(fetched, Nil)
                    Ok([standard, ultrafast, flex, spot])
                  },
                  [],
                ),
                tiers.coalesce,
              )
            False -> extension.Unlisted
          }
        },
        None,
      )),
      extension.ModelProviderPlugin(
        extension.chat_provider(wire, fn(_) { option.None }),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn info(home: String, model: String) -> session_info.Info {
  session_info.Info(
    "",
    "fixture",
    home,
    "routed",
    model,
    types.ChatCompletions,
    session_info.Idle,
    None,
    None,
    None,
    False,
    None,
    None,
    None,
  )
}
