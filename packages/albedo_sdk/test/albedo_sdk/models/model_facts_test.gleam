//// The wildcard retry algorithm must agree with exhaustive small-pattern
//// matching, including overlapping wildcard retries. HTTP E2E cannot cover
//// this combinatorial space or reliably catch exponential work regressions.
//// Layer permutations also catch replacement-order and invalid-shadowing bugs,
//// and section lookups catch one section's entry shadowing another's, without
//// relying on the daemon-wide file cache or background fetch timing.

import albedo_bytes/ids
import albedo_env
import albedo_file
import albedo_model as types
import albedo_property
import albedo_protect
import albedo_sdk/cache_ttl
import albedo_sdk/context_limits
import albedo_sdk/extension
import albedo_sdk/modality_facts
import albedo_sdk/model_facts
import albedo_sdk/reasoning_facts
import gleam/bit_array
import gleam/dict
import gleam/dynamic
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/string
import gleeunit/should
import qcheck

fn words(alphabet: List(String), length: Int) -> List(String) {
  case length {
    0 -> [""]
    _ -> {
      let shorter = words(alphabet, length - 1)
      list.append(
        [""],
        list.flat_map(alphabet, fn(head) {
          list.map(shorter, fn(tail) { head <> tail })
        }),
      )
    }
  }
}

// An intentionally exhaustive oracle for bounded inputs; the production
// matcher must not explore both branches recursively on long inputs.
fn exhaustive(pattern: List(String), value: List(String)) -> Bool {
  case pattern, value {
    [], [] -> True
    ["*", ..rest], _ ->
      exhaustive(rest, value)
      || case value {
        [_, ..tail] -> exhaustive(pattern, tail)
        [] -> False
      }
    [head, ..rest], [letter, ..tail] -> head == letter && exhaustive(rest, tail)
    _, _ -> False
  }
}

pub fn wildcard_retry_agrees_with_exhaustive_matching_test() -> Nil {
  list.each(words(["a", "b", "*"], 5), fn(pattern) {
    list.each(words(["a", "b"], 4), fn(value) {
      model_facts.matches_glob(pattern, value)
      |> should.equal(exhaustive(
        string.to_graphemes(pattern),
        string.to_graphemes(value),
      ))
    })
  })
}

pub fn repeated_wildcards_fail_without_exponential_backtracking_test() -> Nil {
  let pattern = string.repeat("*a", 24) <> "b"
  model_facts.matches_glob(pattern, string.repeat("a", 48))
  |> should.be_false
}

pub fn wildcard_matches_unicode_graphemes_and_only_star_is_special_test() -> Nil {
  model_facts.matches_glob("É*👩‍💻?", "éclair👩‍💻?") |> should.be_true
  model_facts.matches_glob("é*", "éclair") |> should.be_true
  model_facts.matches_glob("a?", "ab") |> should.be_false
  model_facts.matches_glob("[ab]", "a") |> should.be_false
}

fn object(fields: List(#(String, dynamic.Dynamic))) -> dynamic.Dynamic {
  fields
  |> list.map(fn(pair) { #(dynamic.string(pair.0), pair.1) })
  |> dynamic.properties
}

fn entry(id: String, policy: String) -> dict.Dict(String, dynamic.Dynamic) {
  dict.from_list([
    #("id", dynamic.string(id)),
    #("cache", object([#("policy", dynamic.string(policy))])),
    #("evidence", dynamic.string("measured")),
  ])
}

fn cache(
  layers: List(#(String, List(dict.Dict(String, dynamic.Dynamic)))),
) -> List(cache_ttl.Entry) {
  model_facts.merge_layers(layers)
  |> model_facts.decode_section("cache", cache_ttl.entry_decoder(), [])
  |> fn(table: model_facts.Table(cache_ttl.Entry)) { table.entries }
}

pub fn three_layers_keep_replacements_in_place_and_new_ids_first_test() -> Nil {
  let defaults = [entry("specific", "fixed"), entry("general", "evict")]
  let remote = [entry("general", "refresh"), entry("gateway", "evict")]
  // Replacement position in the incoming layer must not move the old entry.
  list.each(
    [
      [
        entry("general", "fixed"),
        entry("laptop", "refresh"),
        entry("gateway", "fixed"),
      ],
      [
        entry("gateway", "fixed"),
        entry("general", "fixed"),
        entry("laptop", "refresh"),
      ],
    ],
    fn(local) {
      cache([#("default", defaults), #("remote", remote), #("local", local)])
      |> list.map(fn(e) { #(e.id, e.layer, e.policy) })
      |> should.equal([
        #("laptop", "local", cache_ttl.Refresh),
        #("gateway", "local", cache_ttl.Fixed),
        #("specific", "default", cache_ttl.Fixed),
        #("general", "local", cache_ttl.Fixed),
      ])
    },
  )
}

pub fn invalid_override_shadows_previous_entry_before_decoding_test() -> Nil {
  cache([
    #("default", [entry("specific", "fixed"), entry("general", "evict")]),
    #("local", [entry("general", "invalid")]),
  ])
  |> list.map(fn(e) { #(e.id, e.layer, e.policy) })
  |> should.equal([#("specific", "default", cache_ttl.Fixed)])
}

pub fn an_entry_without_a_section_leaves_that_sections_lookup_alone_test() -> Nil {
  let gemini =
    dict.from_list([
      #("id", dynamic.string("gemini")),
      #("match", object([#("model", dynamic.string("gemini-*"))])),
      #("media", object([])),
    ])
  let entries =
    cache([#("default", [entry("implicit", "evict")]), #("local", [gemini])])
  model_facts.first(entries, fn(e) { e.match }, "", "", "gemini-3")
  |> option.map(fn(e) { e.id })
  |> should.equal(Some("implicit"))
}

pub fn entries_in_the_old_table_shapes_read_as_their_section_test() -> Nil {
  let assert Ok(layer) =
    object([
      #(
        "entries",
        dynamic.list([
          object([
            #("id", dynamic.string("old-cache")),
            #("policy", dynamic.string("fixed")),
            #("tiers", dynamic.list([object([#("seconds", dynamic.int(60))])])),
            #("evidence", dynamic.string("measured")),
          ]),
          object([
            #("id", dynamic.string("old-context")),
            #("contextTokens", dynamic.int(100_000)),
            #("note", dynamic.string("kept")),
          ]),
        ]),
      ),
    ])
    |> model_facts.validate_layer
  let merged = model_facts.merge_layers([#("cache-ttl", layer)])
  let cached =
    model_facts.decode_section(merged, "cache", cache_ttl.entry_decoder(), [])
  list.map(cached.entries, fn(e) { #(e.id, e.layer, e.policy, e.tiers) })
  |> should.equal([
    #(
      "old-cache",
      "cache-ttl",
      cache_ttl.Fixed,
      Some([cache_ttl.Tier(60, None)]),
    ),
  ])
  let context =
    model_facts.decode_section(
      merged,
      "context",
      context_limits.entry_decoder(),
      [],
    )
  list.map(context.entries, fn(e) { #(e.id, e.context_tokens, e.note) })
  |> should.equal([#("old-context", 100_000, "kept")])
}

pub fn a_fallback_catalog_cannot_hide_the_serving_routes_window_test() -> Nil {
  let route = #("openai", Some("https://private.test/api"), "private-model")
  let catalog = #("other", Some("https://catalog.test"), "alias")
  let entry = fn(provider, host, model, tokens) {
    context_limits.Entry(
      provider,
      "local",
      model_facts.Match(Some([provider]), Some([host]), Some([model])),
      tokens,
      "",
    )
  }
  let own = entry("openai", "private.test", "private-model", 262_144)
  let other = entry("other", "catalog.test", "alias", 400_000)
  assert context_limits.lookup([other, own], route, catalog) == Some(own)
  assert context_limits.lookup([other], route, catalog) == Some(other)
}

pub fn reasoning_section_normalizes_efforts_and_validates_default_test() -> Nil {
  let make = fn(id, reasoning) {
    dict.from_list([
      #("id", dynamic.string(id)),
      #("reasoning", object(reasoning)),
    ])
  }
  let merged =
    model_facts.merge_layers([
      #("local", [
        make("gufo", [
          #(
            "efforts",
            dynamic.list([
              dynamic.string("max"),
              dynamic.string("low"),
              dynamic.string("high"),
              dynamic.string("low"),
            ]),
          ),
          #("default", dynamic.string("high")),
        ]),
        make("no-default", [
          #(
            "efforts",
            dynamic.list([dynamic.string("high"), dynamic.string("low")]),
          ),
        ]),
        make("cleared", [#("efforts", dynamic.list([]))]),
        make("bad-effort", [
          #(
            "efforts",
            dynamic.list([dynamic.string("low"), dynamic.string("turbo")]),
          ),
        ]),
        make("default-not-offered", [
          #(
            "efforts",
            dynamic.list([dynamic.string("low"), dynamic.string("high")]),
          ),
          #("default", dynamic.string("medium")),
        ]),
        make("empty-with-default", [
          #("efforts", dynamic.list([])),
          #("default", dynamic.string("high")),
        ]),
      ]),
    ])
  let table =
    model_facts.decode_section(
      merged,
      "reasoning",
      reasoning_facts.entry_decoder(),
      [],
    )
  list.map(table.entries, fn(e) { #(e.id, e.efforts, e.default_effort) })
  |> should.equal([
    #("gufo", [types.Low, types.High, types.Max], Some(types.High)),
    #("no-default", [types.Low, types.High], None),
    #("cleared", [], None),
  ])
}

pub fn modalities_section_normalizes_and_rejects_empty_inputs_test() -> Nil {
  let make = fn(id, input) {
    dict.from_list([
      #("id", dynamic.string(id)),
      #("modalities", object([#("input", dynamic.list(input))])),
    ])
  }
  let merged =
    model_facts.merge_layers([
      #("local", [
        make("vision", [
          dynamic.string(" Text "),
          dynamic.string("IMAGE"),
          dynamic.string("text"),
        ]),
        make("text-only", [dynamic.string("text")]),
        make("empty", []),
        make("blank", [dynamic.string("   ")]),
      ]),
    ])
  let table =
    model_facts.decode_section(
      merged,
      "modalities",
      modality_facts.entry_decoder(),
      [],
    )
  list.map(table.entries, fn(e) { #(e.id, e.input) })
  |> should.equal([
    #("vision", ["text", "image"]),
    #("text-only", ["text"]),
  ])
}

pub fn reasoning_and_modalities_sections_are_independent_and_prefer_route_test() -> Nil {
  let route = #("openai", Some("https://openwebui.test/api"), "Gufo-Model")
  let fallback = #("other", Some("https://catalog.test"), "alias")
  let merged =
    model_facts.merge_layers([
      #("local", [
        dict.from_list([
          #("id", dynamic.string("route-reasoning")),
          #(
            "match",
            object([
              #("extension", dynamic.string("openai")),
              #("host", dynamic.string("openwebui.test")),
              #("model", dynamic.string("Gufo-Model")),
            ]),
          ),
          #(
            "reasoning",
            object([
              #(
                "efforts",
                dynamic.list([
                  dynamic.string("low"),
                  dynamic.string("high"),
                  dynamic.string("max"),
                ]),
              ),
            ]),
          ),
        ]),
        dict.from_list([
          #("id", dynamic.string("host-modalities")),
          #(
            "match",
            object([
              #("host", dynamic.string("openwebui.test")),
              #("model", dynamic.string("*Gufo*")),
            ]),
          ),
          #(
            "modalities",
            object([
              #(
                "input",
                dynamic.list([dynamic.string("text"), dynamic.string("image")]),
              ),
            ]),
          ),
        ]),
        dict.from_list([
          #("id", dynamic.string("fallback-reasoning")),
          #("match", object([#("model", dynamic.string("alias"))])),
          #(
            "reasoning",
            object([#("efforts", dynamic.list([dynamic.string("medium")]))]),
          ),
        ]),
      ]),
    ])
  let reasoning =
    model_facts.decode_section(
      merged,
      "reasoning",
      reasoning_facts.entry_decoder(),
      [],
    )
  let modalities =
    model_facts.decode_section(
      merged,
      "modalities",
      modality_facts.entry_decoder(),
      [],
    )
  let assert Some(r) =
    reasoning_facts.lookup(reasoning.entries, route, fallback)
  assert r.id == "route-reasoning"
  assert r.efforts == [types.Low, types.High, types.Max]
  let assert Some(m) =
    modality_facts.lookup(modalities.entries, route, fallback)
  assert m.id == "host-modalities"
  assert m.input == ["text", "image"]
}

pub fn with_reasoning_updates_efforts_and_default_effort_invariants_test() -> Nil {
  let provider_info =
    extension.ModelInfo(
      ..extension.blank_model("m", "openai"),
      efforts: [types.Low, types.Medium, types.High],
      default_effort: Some(types.Medium),
      default_effort_source: "provider",
      source: "catalog",
    )
  // Explicit default from the fact overrides provider default.
  let with_default =
    extension.with_reasoning(
      provider_info,
      [types.Low, types.High, types.Max],
      Some(types.High),
      "reasoning (gufo)",
    )
  assert with_default.efforts == [types.Low, types.High, types.Max]
  assert with_default.default_effort == Some(types.High)
  assert with_default.default_effort_source == "provider"
  assert with_default.source == "catalog; reasoning (gufo)"

  // Omitting default clears a provider default no longer in efforts.
  let cleared_default =
    extension.with_reasoning(
      provider_info,
      [types.Low, types.High, types.Max],
      None,
      "reasoning (gufo)",
    )
  assert cleared_default.default_effort == None

  // Omitting default keeps a provider default that is still in efforts.
  let kept_default =
    extension.with_reasoning(
      provider_info,
      [types.Low, types.Medium],
      None,
      "reasoning (gufo)",
    )
  assert kept_default.default_effort == Some(types.Medium)

  // An Albedo fallback default follows the new list.
  let albedo_info =
    extension.ModelInfo(
      ..extension.blank_model("m", "claude"),
      efforts: [types.Low, types.High],
      default_effort: Some(types.High),
      default_effort_source: "albedo",
    )
  let updated_albedo =
    extension.with_reasoning(
      albedo_info,
      [types.Low, types.Medium],
      None,
      "reasoning (cap)",
    )
  assert updated_albedo.default_effort == Some(types.Medium)
  assert updated_albedo.default_effort_source == "albedo"
  assert updated_albedo.source == "reasoning (cap)"

  let empty_albedo =
    extension.with_reasoning(albedo_info, [], None, "reasoning (none)")
  assert empty_albedo.efforts == []
  assert empty_albedo.default_effort == None
}

pub fn model_info_applies_context_reasoning_and_modalities_from_local_file_test() -> Nil {
  use home <- with_home
  let endpoint = Some("https://openwebui.narwhal-snapper.ts.net/api")
  let table =
    "{\"version\":1,\"entries\":[{\"id\":\"mistral-gufo\",\"match\":{\"extension\":\"openai\",\"host\":\"openwebui.narwhal-snapper.ts.net\",\"model\":\"Mistral-5-Nano-Gufo\"},\"context\":{\"tokens\":262144},\"reasoning\":{\"efforts\":[\"low\",\"high\",\"max\"],\"default\":\"high\"},\"modalities\":{\"input\":[\"text\",\"image\"]}},{\"id\":\"reasoning-only\",\"match\":{\"extension\":\"openai\",\"model\":\"Only-Reasoner\"},\"reasoning\":{\"efforts\":[\"low\",\"high\"]}},{\"id\":\"clear-efforts\",\"match\":{\"extension\":\"openai\",\"model\":\"No-Reason\"},\"reasoning\":{\"efforts\":[]}}]}"
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "model-facts.json"),
      bit_array.from_string(table),
    )

  // Absent from every catalog: model-facts supplies context, reasoning, modalities.
  let assert Some(info) =
    extension.model_info([], "openai", "Mistral-5-Nano-Gufo", endpoint)
  assert info.context_tokens == Some(262_144)
  assert info.efforts == [types.Low, types.High, types.Max]
  assert info.default_effort == Some(types.High)
  assert info.default_effort_source == "provider"
  assert info.input_modalities == ["text", "image"]
  assert info.source
    == "context-limits (mistral-gufo); reasoning (mistral-gufo); modalities (mistral-gufo)"

  // Reasoning-only fact does not invent context or modalities.
  let assert Some(only_r) =
    extension.model_info([], "openai", "Only-Reasoner", endpoint)
  assert only_r.context_tokens == None
  assert only_r.input_modalities == []
  assert only_r.efforts == [types.Low, types.High]

  // Unmatched model without a catalog still returns None.
  assert extension.model_info([], "openai", "Unlisted-Model", endpoint) == None

  // Matching model-facts override catalog efforts, modalities, and context.
  let catalog_ext =
    extension.Extension(
      "openai",
      "fixture",
      [],
      [
        extension.ModelsPlugin(extension.ModelCatalog(
          fn(id, url) {
            Some(
              extension.ModelInfo(
                ..extension.blank_model(id, "openai"),
                context_tokens: Some(131_072),
                efforts: [types.Low, types.Medium, types.High],
                input_modalities: ["text"],
                endpoint: url,
                source: "fixture catalog",
              ),
            )
          },
          fn(_, _, _) { extension.Unlisted },
          None,
        )),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let assert Some(overridden) =
    extension.model_info(
      [catalog_ext],
      "openai",
      "Mistral-5-Nano-Gufo",
      endpoint,
    )
  assert overridden.context_tokens == Some(262_144)
  assert overridden.efforts == [types.Low, types.High, types.Max]
  assert overridden.default_effort == Some(types.High)
  assert overridden.input_modalities == ["text", "image"]

  // Explicit empty efforts list clears catalog efforts.
  let assert Some(cleared) =
    extension.model_info([catalog_ext], "openai", "No-Reason", endpoint)
  assert cleared.efforts == []
  assert cleared.context_tokens == Some(131_072)
  assert cleared.input_modalities == ["text"]
}

fn with_home(body: fn(String) -> a) -> a {
  let previous = albedo_env.lookup("ALBEDO_HOME")
  let home = "/tmp/albedo-model-facts-test-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(home)
  albedo_env.set("ALBEDO_HOME", home)
  albedo_protect.finally(run: fn() { body(home) }, after: fn() {
    case previous {
      Some(prev) -> albedo_env.set("ALBEDO_HOME", prev)
      None -> albedo_env.unset("ALBEDO_HOME")
    }
    let _ = albedo_file.delete_tree(home)
    Nil
  })
}

/// A model fact sets the default window. Whatever larger window the catalog
/// knows, from its cap or its own default, is what raising the cap allows.
pub fn a_context_limit_keeps_the_catalogs_larger_window_as_the_cap_test() -> Nil {
  let info = fn(context_tokens, max_context_tokens, source) {
    extension.ModelInfo(
      ..extension.blank_model("model", "provider"),
      context_tokens:,
      max_context_tokens:,
      source:,
      endpoint: Some("https://serving.test"),
      max_output_tokens: Some(64),
    )
  }
  list.each(
    [
      // The catalog's cap, its default, and the fact, with the cap kept.
      #(None, None, None),
      #(Some(100), None, None),
      #(Some(200), None, None),
      #(Some(300), None, Some(300)),
      #(None, Some(200), None),
      #(None, Some(300), Some(300)),
      #(Some(100), Some(300), Some(300)),
      #(Some(300), Some(100), Some(300)),
      #(Some(100), Some(150), None),
    ],
    fn(known) {
      let #(context_tokens, max_context_tokens, cap) = known
      let limited = fn(source) {
        extension.with_context_limit(
          info(context_tokens, max_context_tokens, source),
          200,
          "context-limits (fact)",
        )
      }
      assert limited("") == info(Some(200), cap, "context-limits (fact)")
      assert limited("catalog")
        == info(Some(200), cap, "catalog; context-limits (fact)")
    },
  )
}

// Generated layers ------------------------------------------------------------

/// Layers over a four-id domain, so most ids are overridden, some only once,
/// in any order within a layer.
fn layers_generator() -> qcheck.Generator(List(List(#(String, String)))) {
  let pick = fn(values: List(String)) {
    let assert [first, ..rest] = list.map(values, qcheck.return)
    qcheck.from_generators(first, rest)
  }
  qcheck.generic_list(
    qcheck.generic_list(
      qcheck.tuple2(
        pick(["a", "b", "c", "d"]),
        pick(["fixed", "evict", "refresh"]),
      ),
      qcheck.bounded_int(0, 4),
    ),
    qcheck.bounded_int(1, 3),
  )
}

/// The documented merge, recomputed: every id once, with the fields of the
/// last layer that has it, ordered by the layer that first introduced it,
/// newer introductions first, then by its place in that layer.
fn merged_model(
  layers: List(#(String, List(#(String, String)))),
) -> List(#(String, String, String)) {
  let indexed = list.index_map(layers, fn(layer, index) { #(index, layer) })
  let ids =
    list.flat_map(layers, fn(layer) { list.map(layer.1, fn(e) { e.0 }) })
    |> list.unique
  list.map(ids, fn(id) {
    let defining =
      list.filter_map(indexed, fn(layer) {
        let #(index, #(name, entries)) = layer
        list.index_map(entries, fn(e, position) { #(e, position) })
        |> list.find(fn(e) { e.0.0 == id })
        |> result_map(fn(e) { #(index, name, e.0.1, e.1) })
      })
    let assert Ok(#(intro, _, _, position)) = list.first(defining)
    let assert Ok(#(_, name, policy, _)) = list.last(defining)
    #(#(intro, position), #(id, name, policy))
  })
  |> list.sort(fn(a, b) {
    int.compare(b.0.0, a.0.0)
    |> order.break_tie(int.compare(a.0.1, b.0.1))
  })
  |> list.map(fn(entry) { entry.1 })
}

fn result_map(result: Result(a, Nil), f: fn(a) -> b) -> Result(b, Nil) {
  case result {
    Ok(value) -> Ok(f(value))
    Error(Nil) -> Error(Nil)
  }
}

fn unique_ids(entries: List(#(String, String))) -> List(#(String, String)) {
  list.fold(entries, [], fn(kept, e) {
    case list.any(kept, fn(k: #(String, String)) { k.0 == e.0 }) {
      True -> kept
      False -> [e, ..kept]
    }
  })
  |> list.reverse
}

pub fn merged_layers_keep_each_ids_newest_fields_in_place_test() -> Nil {
  use generated <- albedo_property.run(300, layers_generator())
  let layers =
    list.index_map(generated, fn(entries, index) {
      #("layer" <> int.to_string(index), unique_ids(entries))
    })
  cache(
    list.map(layers, fn(layer) {
      #(layer.0, list.map(layer.1, fn(e) { entry(e.0, e.1) }))
    }),
  )
  |> list.map(fn(e) {
    #(e.id, e.layer, case e.policy {
      cache_ttl.Fixed -> "fixed"
      cache_ttl.Evict -> "evict"
      cache_ttl.Refresh -> "refresh"
      cache_ttl.Unknown -> "unknown"
    })
  })
  |> should.equal(merged_model(layers))
}

/// A layer that names one id twice is ambiguous and refused whole; one that
/// does not keeps its entries in order.
pub fn a_layer_with_a_duplicate_id_is_refused_whole_test() -> Nil {
  use generated <- albedo_property.run(300, layers_generator())
  let assert [entries, ..] = generated
  let raw =
    object([
      #(
        "entries",
        dynamic.list(
          list.map(entries, fn(e) {
            object([
              #("id", dynamic.string(e.0)),
              #("cache", object([#("policy", dynamic.string(e.1))])),
              #("evidence", dynamic.string("measured")),
            ])
          }),
        ),
      ),
    ])
  case model_facts.validate_layer(raw), unique_ids(entries) == entries {
    Ok(validated), True ->
      list.map(validated, fn(fields) {
        let assert Ok(id) = dict.get(fields, "id")
        id
      })
      |> should.equal(list.map(entries, fn(e) { dynamic.string(e.0) }))
    Error(_), False -> Nil
    _, _ -> should.fail()
  }
}
