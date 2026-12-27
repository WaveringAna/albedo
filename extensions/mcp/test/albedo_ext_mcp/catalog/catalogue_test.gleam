//// Cache upgrades and byte-based advertised identifiers are compatibility
//// contracts. A live-daemon scenario cannot exercise a pre-migration cache,
//// control which atoms exist when a cache is read, or distinguish UTF-8 byte
//// sanitisation from Unicode character sanitisation.

import albedo_bytes/term
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/catalog/skills
import albedo_ext_mcp/protocol/param_headers
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should

/// A pre-migration cache, including header paths and every summary kind.
/// This guards upgrades and rollback, which live discovery scenarios cannot
/// cover. The terms are built by hand, as the version 2 daemon wrote them,
/// so today's types cannot change the bytes under test.
fn legacy_v2_cache() -> Bool {
  let schema = dynamic.properties([#(text("type"), text("object"))])
  let operation = fn(kind) {
    dynamic.properties([
      #(key("advertised"), text("mcp_legacy_echo_1234567890")),
      #(key("server"), text("legacy")),
      #(key("kind"), key(kind)),
      #(key("raw"), text("echo")),
      #(key("timeout"), dynamic.int(60_000)),
      #(key("description"), text("Untrusted legacy description")),
      #(key("schema"), schema),
      #(
        key("headers"),
        dynamic.list([
          dynamic.array([
            dynamic.list([text("nested"), text("count")]),
            text("Count"),
          ]),
        ]),
      ),
    ])
  }
  let item = fn(fields: List(#(String, String))) {
    dynamic.properties(
      list.map(fields, fn(field) { #(text(field.0), text(field.1)) }),
    )
  }
  let summary =
    dynamic.properties([
      #(key("description"), text("Server instructions")),
      #(
        key("resources"),
        dynamic.list([
          item([#("uri", "file:///old"), #("description", "old resource")]),
        ]),
      ),
      #(
        key("resource_templates"),
        dynamic.list([
          item([#("uriTemplate", "file:///{id}"), #("description", "")]),
        ]),
      ),
      #(
        key("prompts"),
        dynamic.list([
          item([#("name", "review"), #("description", "Review code")]),
        ]),
      ),
    ])
  let legacy =
    dynamic.array([dynamic.int(2), dynamic.list([operation("tool")]), summary])
  let assert Some(saved) = catalogue.saved(Some(term_to_binary(legacy)))
  let written = binary_to_term(catalogue.encode(saved), [atom.create("safe")])
  assert written == legacy
  let #(operations, _) = saved
  let definition = {
    use name <- decode.field("name", decode.string)
    use parameters <- decode.field("parameters", decode.dynamic)
    decode.success(#(name, parameters))
  }
  let assert [legacy_operation] = operations
  let assert Ok(#("mcp_legacy_echo_1234567890", parameters)) =
    json.parse(
      json.to_string(catalogue.definition(legacy_operation, True)),
      definition,
    )
  assert parameters == schema
  let assert [catalogue.Operation(headers:, title:, annotations:, ..)] =
    operations
  // Saved before tool metadata existed: none, and it saves back as it was.
  assert #(title, annotations, legacy_operation.output_schema)
    == #(None, catalogue.no_annotations, None)
  let arguments =
    dynamic.properties([
      #(text("nested"), dynamic.properties([#(text("count"), dynamic.int(7))])),
    ])
  assert param_headers.values(headers, arguments) == [#("Mcp-Param-Count", "7")]
  let rejected = [
    <<"not an external term">>,
    term_to_binary(
      dynamic.array([dynamic.int(1), dynamic.list([]), dynamic.bit_array(<<>>)]),
    ),
    term_to_binary(
      dynamic.array([
        dynamic.int(2),
        dynamic.list([operation("tool")]),
        summary,
        key("extra"),
      ]),
    ),
    term_to_binary(
      dynamic.list([dynamic.int(2), dynamic.list([operation("tool")]), summary]),
    ),
    term_to_binary(
      dynamic.array([
        dynamic.int(2),
        dynamic.list([operation("other")]),
        summary,
      ]),
    ),
  ]
  assert list.all(rejected, fn(bytes) { catalogue.saved(Some(bytes)) == None })
  assert catalogue.saved(None) == None
  True
}

fn key(name: String) -> Dynamic {
  atom.to_dynamic(atom.create(name))
}

fn text(value: String) -> Dynamic {
  dynamic.string(value)
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: Dynamic) -> BitArray

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray, options: List(atom.Atom)) -> Dynamic

pub fn pre_migration_cache_retains_operations_and_header_paths_test() -> Nil {
  legacy_v2_cache() |> should.be_true
}

/// A new daemon reads its cache before anything creates the cache's atoms,
/// and safe decoding refuses atoms the node does not know. Decode in a fresh
/// node that shares only the code path, so atoms this node made cannot hide
/// a missing key. The catalogue uses every key and kind the encoder writes.
fn fresh_node_reads_v2_cache() -> Bool {
  let fresh = full_catalogue()
  let encoded = catalogue.encode(fresh)
  let root = charlist.to_string(code_root_dir())
  let paths =
    code_get_path()
    |> list.filter(fn(path) {
      !string.starts_with(charlist.to_string(path), root)
    })
    |> list.flat_map(fn(path) { [charlist.from_string("-pa"), path] })
  let #(_, peer, _) =
    peer_start_link(
      dynamic.properties([
        #(key("connection"), key("standard_io")),
        #(key("args"), dynamic.list(list.map(paths, charlist_dynamic))),
      ]),
    )
  use <- albedo_protect.finally(after: fn() { peer_stop(peer) })
  // EUnit bounds the whole test, including this first module load in the peer.
  assert peer_call(
      peer,
      catalogue_module(),
      atom.create("saved"),
      [
        Some(encoded),
      ],
      atom.create("infinity"),
    )
    == Some(fresh)
  True
}

/// A catalogue that uses every key and kind the encoder writes.
fn full_catalogue() -> #(List(catalogue.Operation), catalogue.Summary) {
  let object = dynamic.properties([#(text("type"), text("object"))])
  let operation = fn(kind, raw, headers) {
    catalogue.Operation(
      "mcp_fresh_" <> raw,
      "fresh",
      kind,
      raw,
      60_000,
      "Fresh",
      object,
      headers,
      None,
      catalogue.no_annotations,
      None,
    )
  }
  let item = fn(name) { [catalogue.SummaryItem(name, "About " <> name)] }
  let tool =
    catalogue.Operation(
      ..operation(catalogue.Tool, "tool", [#(["nested", "count"], "Count")]),
      title: Some("Fresh tool"),
      annotations: catalogue.Annotations(
        title: Some("Fresh"),
        read_only: Some(True),
        destructive: Some(False),
        idempotent: Some(True),
        open_world: Some(False),
      ),
      // JSON null decodes to the atom `null`, which schemas use for defaults.
      output_schema: Some(
        dynamic.properties([
          #(text("type"), text("object")),
          #(text("default"), term.json_null()),
        ]),
      ),
    )
  #(
    [
      tool,
      operation(catalogue.Resource, "resource", []),
      operation(catalogue.Prompt, "prompt", []),
    ],
    catalogue.Summary(
      "Server instructions",
      item("file:///a"),
      item("file:///{id}"),
      item("review"),
      [
        skills.Listed(
          "skill://fresh/review/SKILL.md",
          "review",
          "Review a change",
        ),
      ],
    ),
  )
}

/// `saved` creates `catalogue.cache_atoms()` before its safe decode. The
/// catalogue module's own literals create those atoms in any node that
/// loads it today, so only this list check catches a key the encoder
/// writes but `cache_atoms()` leaves out.
pub fn the_cache_atoms_cover_every_atom_the_encoder_writes_test() -> Nil {
  let allowed = list.map(catalogue.cache_atoms(), atom.to_string)
  let written =
    binary_to_term(catalogue.encode(full_catalogue()), [])
    |> atoms_in
    |> list.map(atom.to_string)
    |> list.unique
  let missing = list.filter(written, fn(name) { !list.contains(allowed, name) })
  assert missing == []
}

/// Every atom in `term`, walking maps, tuples and lists.
fn atoms_in(term: Dynamic) -> List(atom.Atom) {
  case decode.run(term, atom.decoder()) {
    Ok(found) -> [found]
    Error(_) ->
      case
        is_map(term),
        is_tuple(term),
        decode.run(term, decode.list(decode.dynamic))
      {
        True, _, _ ->
          maps_to_list(term)
          |> list.flat_map(fn(pair) {
            list.append(atoms_in(pair.0), atoms_in(pair.1))
          })
        _, True, _ -> list.flat_map(tuple_to_list(term), atoms_in)
        _, _, Ok(elements) -> list.flat_map(elements, atoms_in)
        _, _, _ -> []
      }
  }
}

@external(erlang, "erlang", "is_map")
fn is_map(term: Dynamic) -> Bool

@external(erlang, "erlang", "is_tuple")
fn is_tuple(term: Dynamic) -> Bool

@external(erlang, "maps", "to_list")
fn maps_to_list(map: Dynamic) -> List(#(Dynamic, Dynamic))

@external(erlang, "erlang", "tuple_to_list")
fn tuple_to_list(tuple: Dynamic) -> List(Dynamic)

fn catalogue_module() -> atom.Atom {
  atom.create("albedo_ext_mcp@catalog@catalogue")
}

type Peer

@external(erlang, "code", "root_dir")
fn code_root_dir() -> charlist.Charlist

@external(erlang, "code", "get_path")
fn code_get_path() -> List(charlist.Charlist)

@external(erlang, "gleam_stdlib", "identity")
fn charlist_dynamic(value: charlist.Charlist) -> Dynamic

/// `{ok, Peer, Node}`.
@external(erlang, "peer", "start_link")
fn peer_start_link(options: Dynamic) -> #(atom.Atom, Peer, atom.Atom)

@external(erlang, "peer", "call")
fn peer_call(
  peer: Peer,
  module: atom.Atom,
  function: atom.Atom,
  arguments: List(Option(BitArray)),
  timeout: atom.Atom,
) -> Option(#(List(catalogue.Operation), catalogue.Summary))

@external(erlang, "peer", "stop")
fn peer_stop(peer: Peer) -> Dynamic

pub fn fresh_node_reads_cache_before_writing_one_test() -> Nil {
  fresh_node_reads_v2_cache() |> should.be_true
}

pub fn advertised_identifiers_keep_byte_sanitisation_and_hash_inputs_test() -> Nil {
  catalogue.advertised("Server.Name", "echo/Tool", catalogue.Tool)
  |> should.equal("mcp_server_name_echo_tool_60afbfaeb3")
  catalogue.advertised("☃", "é", catalogue.Tool)
  |> should.equal("mcp_x_x_ecc8c17faa")
  catalogue.advertised(
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
    "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
    catalogue.Resource,
  )
  |> should.equal(
    "mcp_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_5676ab4f97",
  )
}
