//// Preserve boot-time bytecode without eagerly loading the whole code path.
//// OTP installs can disappear during upgrades, and checkout beams can be
//// rebuilt under a running daemon.
////
//// Code paths stay character lists, as the code server keeps them.

import albedo/composition/extension_cache
import albedo/kernel/python_tree
import albedo/lifecycle/boot_manifest
import albedo_bytes/term
import albedo_env
import albedo_file
import albedo_file/native_path
import albedo_ports
import albedo_process
import albedo_process/local
import albedo_protect
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string

/// The keys `{albedo_code, Name}` of this module's persistent terms and
/// process dictionary entry.
type Key {
  AlbedoCode(name: CodeKey)
}

fn key(name: CodeKey) -> Key {
  AlbedoCode(name)
}

/// Snapshot the mutable application directories under `home`'s `code-cache`
/// and point the code path at the copies, so a rebuilt checkout does not
/// change code this daemon loads later. Directories in a pinned Nix store
/// root stay where they are. A failed snapshot restores the original path
/// and leaves preloading to `start`. `albedo.main` installed the host
/// resources before this, so the priv directory they name is the original
/// one, not the snapshot's.
pub fn prepare(home: String) -> Nil {
  let original = get_path()
  let cache = join(characters_to_list(home), charlist.from_string("code-cache"))
  let _deleted = del_dir_r(cache)
  case albedo_env.lookup("ALBEDO_PRELOAD") {
    Some("0") | Some("1") -> Nil
    _ -> prepare_snapshot(original, cache)
  }
}

fn prepare_snapshot(original: List(Charlist), cache: Charlist) -> Nil {
  let paths = application_paths()
  let pins = pin_store(paths)
  local.put(local.key("albedo/lifecycle/boot_code", key(StorePins)), pins)
  let pinned = list.map(pins, fn(pin) { pin.0 })
  let mutable =
    list.filter(paths, fn(path) {
      case store_root(path.1) {
        Ok(root) -> !list.contains(pinned, root)
        Error(Nil) -> True
      }
    })
  // The worker drops its file lists before readiness.
  case in_worker(fn() { snapshot(cache, mutable) }) {
    Ok(Nil) -> {
      let _cached = put_term(key(Cache), cache)
      Nil
    }
    Error(reason) -> {
      case set_path(original) {
        True -> Nil
        False -> io.println("code snapshot: code path not restored")
      }
      let _deleted = del_dir_r(cache)
      io.println("code snapshot: " <> reason <> "; falling back to preload")
    }
  }
}

/// Remove this daemon's code snapshot, if it made one.
pub fn cleanup() -> Nil {
  case cache() {
    Ok(cache) -> {
      let _deleted = del_dir_r(cache)
      Nil
    }
    Error(Nil) -> Nil
  }
}

fn cache() -> Result(Charlist, Nil) {
  let found = get_term(key(Cache), undefined())
  case found == undefined() {
    True -> Error(Nil)
    False -> Ok(unsafe_charlist(found))
  }
}

/// Load code once the daemon is ready. With a snapshot, warm the modules a
/// first turn needs at low priority. Without one, preload every reachable
/// module, so an install removed later cannot take them away.
pub fn start() -> Nil {
  let preloaded = key(Preloaded)
  case albedo_env.lookup("ALBEDO_PRELOAD"), cache() {
    Some("0"), _ -> {
      let _stored = put_term(preloaded, Ok(0))
      Nil
    }
    _, Ok(_) -> {
      let _stored = put_term(preloaded, Ok(0))
      let _spawned = spawn_opt(warm, [Priority(Low)])
      Nil
    }
    _, Error(Nil) -> {
      process.spawn_unlinked(fn() {
        let outcome = case albedo_protect.attempt(preload) {
          Ok(outcome) -> outcome
          Error(crash) -> Error("preload failed: " <> crash)
        }
        case outcome {
          Ok(_) -> Nil
          Error(detail) -> io.println("code preload: " <> detail)
        }
        let _stored = put_term(preloaded, outcome)
        Nil
      })
      Nil
    }
  }
}

/// Warm modules recorded during the first turn. Log and skip missing modules.
fn warm() -> Nil {
  let _stored = put_term(key(Warmed), warm_batches(boot_manifest.warm(), []))
  Nil
}

fn warm_batches(
  modules: List(Atom),
  skipped: List(Atom),
) -> Result(List(Atom), Nil) {
  case modules {
    [] -> Ok(list.reverse(skipped))
    _ -> {
      let #(batch, rest) = list.split(modules, 2)
      let failed = ensure_loaded(batch)
      list.each(failed, fn(failure) {
        io.println(
          "code warm: skipped "
          <> atom.to_string(failure.0)
          <> ": "
          <> reason_text(failure.1),
        )
      })
      yield()
      warm_batches(
        rest,
        list.append(list.map(failed, fn(failure) { failure.0 }), skipped),
      )
    }
  }
}

/// `Ok(count)` once every reachable module is loaded, or an error naming the
/// modules that would not load. Each of those still fails only when called.
fn preload() -> Result(Int, String) {
  let index = index()
  let apps = close([], [atom.create("albedo")], index)
  let albedo_ebin =
    join(lib_dir(charlist.from_string("albedo")), charlist.from_string("ebin"))
  let directories = case albedo_env.lookup("ALBEDO_PRELOAD") {
    Some("1") -> [albedo_ebin]
    _ -> [albedo_ebin, ..list.map(application_paths(), fn(path) { path.1 })]
  }
  let #(discovered, unreadable) =
    directories
    |> list.unique
    |> list.flat_map(beams)
    |> result.partition
  let modules =
    term.unique_sorted(list.append(discovered, list.flat_map(apps, app_modules)))
  let refused =
    ensure_loaded(modules)
    |> list.map(fn(failure) { atom.to_string(failure.0) })
  case list.append(unreadable, refused) {
    [] -> Ok(list.length(modules))
    failed -> {
      let names = list.take(failed, 10) |> string.join(", ")
      Error(
        int.to_string(list.length(failed))
        <> " modules did not preload: "
        <> names,
      )
    }
  }
}

/// Load every module of these applications now. A module that will not load
/// still fails only when it is called, as it would lazily.
pub fn load_applications(names: List(Atom)) -> Nil {
  let _failed =
    names
    |> list.flat_map(app_modules)
    |> ensure_loaded
  Nil
}

/// Whether the Erlang install this node was started from is gone.
pub fn runtime_removed() -> Bool {
  !is_dir(join(root_dir(), charlist.from_string("lib")))
}

// ---- snapshot -------------------------------------------------------------------

/// Every application directory on the code path, as `#(AppFile, Ebin)`.
fn application_paths() -> List(#(Charlist, Charlist)) {
  list.flat_map(get_path(), fn(ebin) {
    wildcard(join(ebin, charlist.from_string("*.app")))
    |> list.map(fn(file) { #(file, ebin) })
  })
}

fn store_root(path: Charlist) -> Result(Charlist, Nil) {
  case list.map(split(path), charlist.to_string) {
    ["/", "nix", "store", root, ..] ->
      Ok(join(charlist.from_string("/nix/store"), charlist.from_string(root)))
    _ -> Error(Nil)
  }
}

/// One open file per store root makes Nix's runtime GC-root scan retain it.
/// Raw descriptors belong to the daemon's main process, not the copy worker.
fn pin_store(paths: List(#(Charlist, Charlist))) -> List(#(Charlist, File)) {
  paths
  |> list.filter_map(fn(path) {
    store_root(path.1)
    |> result.map(fn(root) { #(root, path.0) })
  })
  |> dict.from_list
  |> dict.to_list
  |> list.filter_map(fn(entry) {
    open(entry.1, [Read, Raw, Binary])
    |> result.map(fn(file) { #(entry.0, file) })
    |> result.replace_error(Nil)
  })
}

/// Run `work` in a new process and answer its result. A crash is an error.
fn in_worker(work: fn() -> Result(a, String)) -> Result(a, String) {
  let reply = process.new_subject()
  let worker =
    process.spawn_unlinked(fn() {
      process.send(reply, case albedo_protect.attempt(work) {
        Ok(result) -> result
        Error(crash) -> Error(crash)
      })
    })
  let monitor = process.monitor(worker)
  let outcome =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(down) {
      Error(albedo_process.describe_down(down))
    })
    |> process.selector_receive_forever
  process.demonitor_process(monitor)
  outcome
}

fn snapshot(
  cache: Charlist,
  paths: List(#(Charlist, Charlist)),
) -> Result(Nil, String) {
  case clone_paths(cache, paths) {
    Ok(cloned) -> publish_paths(cloned)
    Error(Nil) -> {
      let _deleted = del_dir_r(cache)
      copy_paths(cache, paths)
    }
  }
}

/// On macOS, clone each directory tree in one call per root. Elsewhere, or
/// when cloning fails, the caller copies instead.
fn clone_paths(
  cache: Charlist,
  paths: List(#(Charlist, Charlist)),
) -> Result(List(#(Charlist, Charlist)), Nil) {
  let python = case albedo_env.os_type() {
    albedo_env.Unix("darwin") ->
      python_tree.local_paths()
      |> result.map(fn(paths) { paths.0 })
      |> result.replace_error(Nil)
    _ -> Error(Nil)
  }
  case paths, python {
    [], _ -> Ok([])
    _, Ok(python) -> {
      let roots =
        term.unique_sorted(
          list.map(paths, fn(path) { clone_root(path.1, cache) }),
        )
      let targets =
        roots
        |> list.index_map(fn(root, index) {
          #(
            root,
            join_all([
              cache,
              charlist.from_string(int.to_string(index + 1)),
              basename_only(root),
            ]),
          )
        })
        |> dict.from_list
      use _ <- result.try(
        list.try_each(dict.values(targets), fn(target) {
          ensure_parent(target) |> result.replace_error(Nil)
        }),
      )
      use pairs <- result.try(
        list.try_map(roots, fn(root) {
          use target <- result.map(dict.get(targets, root))
          [charlist.to_string(root), charlist.to_string(target)]
        }),
      )
      let arguments = list.flatten(pairs)
      let port =
        albedo_ports.open(python, [
          albedo_ports.Binary,
          albedo_ports.ExitStatus,
          albedo_ports.Hide,
          albedo_ports.Args(["-I", "-S", "-c", clone_script, ..arguments]),
          albedo_ports.UseStdio,
          albedo_ports.StderrToStdout,
        ])
      case albedo_ports.collect(port, 60_000) {
        Ok(#(0, _)) ->
          list.try_map(paths, fn(path) {
            use cloned <- result.map(cloned_path(path.1, cache, targets))
            #(path.0, cloned)
          })
        _ -> Error(Nil)
      }
    }
    _, Error(Nil) -> Error(Nil)
  }
}

const clone_script =
  "import ctypes, os, sys
clone = ctypes.CDLL('/usr/lib/libSystem.B.dylib').clonefile
for source, destination in zip(sys.argv[1::2], sys.argv[2::2]):
    if clone(os.fsencode(source), os.fsencode(destination), 0) != 0:
        raise SystemExit(1)
"

fn cloned_path(
  ebin: Charlist,
  cache: Charlist,
  targets: dict.Dict(Charlist, Charlist),
) -> Result(Charlist, Nil) {
  let root = clone_root(ebin, cache)
  use target <- result.map(dict.get(targets, root))
  let relative = list.drop(split(ebin), list.length(split(root)))
  join_all([target, ..relative])
}

/// The directory a clone copies for `ebin`: its application's parent, unless
/// that parent holds the cache itself.
fn clone_root(ebin: Charlist, cache: Charlist) -> Charlist {
  let root = dirname(dirname(ebin))
  case is_prefix(split(root), split(cache)) {
    True -> dirname(ebin)
    False -> root
  }
}

fn publish_paths(paths: List(#(Charlist, Charlist))) -> Result(Nil, String) {
  let replacements =
    paths
    |> list.map(fn(path) {
      #(
        join(
          lib_dir(basename(path.0, charlist.from_string(".app"))),
          charlist.from_string("ebin"),
        ),
        path.1,
      )
    })
    |> dict.from_list
  let published =
    list.map(get_path(), fn(path) {
      dict.get(replacements, path) |> result.unwrap(path)
    })
  // The published directories no longer change, so the code server can list
  // each once instead of asking every one for every module it loads.
  case set_path_cached(published, atom.create("cache")) {
    True -> Ok(Nil)
    False -> Error("code path not published")
  }
}

/// Publish paths only after the complete snapshot exists. A failed copy
/// leaves every original path intact for the preload fallback.
fn copy_paths(
  cache: Charlist,
  paths: List(#(Charlist, Charlist)),
) -> Result(Nil, String) {
  let failures =
    paths
    |> list.map(fn(path) {
      let reply = process.new_subject()
      let worker =
        process.spawn_unlinked(fn() {
          process.send(reply, snapshot_app(path.0, path.1, cache))
        })
      #(reply, process.monitor(worker))
    })
    |> list.filter_map(fn(worker) {
      let #(reply, monitor) = worker
      let outcome =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(down) {
          Error(albedo_process.describe_down(down))
        })
        |> process.selector_receive_forever
      process.demonitor_process(monitor)
      case outcome {
        Ok(Nil) -> Error(Nil)
        Error(reason) -> Ok(reason)
      }
    })
  case failures {
    [] -> {
      // A sealed albedo app's extension cache belongs to these beams, and
      // `extension_cache.load` reads it beside the app the code path names.
      list.each(paths, fn(path) {
        case file_stem(path.0, ".app") {
          "albedo" ->
            extension_cache.carry(
              charlist.to_string(dirname(path.1)),
              charlist.to_string(dirname(app_ebin(cache, path.0))),
            )
          _ -> Nil
        }
      })
      paths
      |> list.map(fn(path) { #(path.0, app_ebin(cache, path.0)) })
      |> publish_paths
    }
    _ -> Error("snapshot_failed: " <> string.join(failures, ", "))
  }
}

fn app_ebin(cache: Charlist, resource: Charlist) -> Charlist {
  join_all([
    cache,
    basename(resource, charlist.from_string(".app")),
    charlist.from_string("ebin"),
  ])
}

fn snapshot_app(
  app: Charlist,
  ebin: Charlist,
  cache: Charlist,
) -> Result(Nil, String) {
  let destination = app_ebin(cache, app)
  use _ <- result.try(
    ensure_parent(join(destination, charlist.from_string(".keep")))
    |> result.replace_error("snapshot directory not made"),
  )
  let installed = lists_prefix(root_dir(), ebin)
  use _ <- result.try(
    list.append(
      wildcard(join(ebin, charlist.from_string("*.beam"))),
      wildcard(join(ebin, charlist.from_string("*.app"))),
    )
    |> list.try_each(fn(source) {
      let target = join(destination, basename_only(source))
      case installed && result.is_ok(make_link(source, target)) {
        True -> Ok(Nil)
        False ->
          copy_raw(#(source, [Raw]), #(target, [Raw]))
          |> result.replace(Nil)
          |> result.replace_error("beam not copied")
      }
    }),
  )
  let priv = join(dirname(ebin), charlist.from_string("priv"))
  case is_dir(priv) {
    True ->
      make_symlink(
        priv,
        join(dirname(destination), charlist.from_string("priv")),
      )
      |> result.replace_error("priv not linked")
    False -> Ok(Nil)
  }
}

// ---- reachable applications -----------------------------------------------------

/// The applications reachable from the daemon: declared dependencies and the
/// owners of every module an application's code imports. Build tools on the
/// code path, such as Elixir and Mix, stay out unless something calls into
/// them.
fn close(
  done: List(Atom),
  pending: List(Atom),
  index: dict.Dict(String, Charlist),
) -> List(Atom) {
  case pending {
    [] -> list.reverse(done)
    [app, ..rest] ->
      case list.contains(done, app) {
        True -> close(done, rest, index)
        False -> {
          let declared =
            list.append(
              app_key(app, Applications),
              app_key(app, IncludedApplications),
            )
          let called =
            app_modules(app)
            |> list.flat_map(imports)
            |> list.filter_map(fn(module) {
              dict.get(index, atom.to_string(module))
            })
            |> term.unique_sorted
            |> list.filter_map(app_identity)
          close(
            [app, ..done],
            list.append(rest, term.unique_sorted(list.append(declared, called))),
            index,
          )
        }
      }
  }
}

fn imports(module: Atom) -> List(Atom) {
  let file =
    where_is_file(charlist.from_string(atom.to_string(module) <> ".beam"))
  case decode.run(file, decode.list(decode.int)) {
    Error(_) -> []
    Ok(_) ->
      case
        beam_chunks(unsafe_charlist(file), [Imports])
        |> decode.run(imports_chunk())
      {
        Ok(imported) -> term.unique_sorted(imported)
        Error(_) -> []
      }
  }
}

/// The modules of `{ok, {_, [{imports, [{M, F, A}]}]}}`.
fn imports_chunk() -> decode.Decoder(List(Atom)) {
  decode.at(
    [1, 1],
    decode.list(decode.at([1], decode.list(decode.at([0], atom.decoder())))),
  )
  |> decode.map(list.flatten)
}

/// Module to application for every application directory on the code path.
fn index() -> dict.Dict(String, Charlist) {
  application_paths()
  |> list.flat_map(fn(path) {
    let #(resource, directory) = path
    wildcard(join(directory, charlist.from_string("*.beam")))
    |> list.map(fn(beam) { #(file_stem(beam, ".beam"), resource) })
  })
  |> dict.from_list
}

// Read the application resource only when a reachable import needs its owner.
fn app_identity(resource: Charlist) -> Result(Atom, Nil) {
  let text = file_stem(resource, ".app")
  case atom.get(text) {
    Ok(app) -> Ok(app)
    Error(_) -> {
      use terms <- result.try(
        native_path.consult(resource) |> result.replace_error(Nil),
      )
      use app <- result.try(case terms {
        [spec] ->
          decode.run(spec, decode.at([1], atom.decoder()))
          |> result.replace_error(Nil)
        _ -> Error(Nil)
      })
      case atom.to_string(app) == text {
        True -> Ok(app)
        False -> Error(Nil)
      }
    }
  }
}

fn file_stem(file: Charlist, extension: String) -> String {
  charlist.to_string(basename(file, charlist.from_string(extension)))
}

fn app_modules(app: Atom) -> List(Atom) {
  app_key(app, Modules)
}

fn app_key(app: Atom, name: ApplicationKey) -> List(Atom) {
  let _loaded = load_application(app)
  get_key(app, name)
  |> decode.run(decode.at([1], decode.list(atom.decoder())))
  |> result.unwrap([])
}

/// Read the identity from the BEAM header when this VM has never seen the name.
fn beams(directory: Charlist) -> List(Result(Atom, String)) {
  wildcard(join(directory, charlist.from_string("*.beam")))
  |> list.map(fn(file) {
    let name = file_stem(file, ".beam")
    case atom.get(name) {
      Ok(module) -> Ok(module)
      Error(_) ->
        case
          decode.run(beam_chunks(file, []), decode.at([1, 0], atom.decoder()))
        {
          Ok(module) ->
            case atom.to_string(module) == name {
              True -> Ok(module)
              False -> Error(name)
            }
          Error(_) -> Error(name)
        }
    }
  })
}

/// The modules that would not load, with why.
fn ensure_loaded(modules: List(Atom)) -> List(#(Atom, Dynamic)) {
  let answer = ensure_modules_loaded(modules)
  case answer == ok() {
    True -> []
    False ->
      answer
      |> decode.run(decode.at(
        [1],
        decode.list({
          use module <- decode.field(0, atom.decoder())
          use reason <- decode.field(1, decode.dynamic)
          decode.success(#(module, reason))
        }),
      ))
      |> result.unwrap([])
  }
}

fn is_prefix(prefix: List(a), whole: List(a)) -> Bool {
  case prefix, whole {
    [], _ -> True
    [first, ..prefix], [next, ..whole] if first == next ->
      is_prefix(prefix, whole)
    _, _ -> False
  }
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

fn undefined() -> Dynamic {
  atom.to_dynamic(atom.create("undefined"))
}

/// An atom reason as Erlang prints it, or any other term inspected.
fn reason_text(reason: Dynamic) -> String {
  case decode.run(reason, atom.decoder()) {
    Ok(name) -> atom.to_string(name)
    Error(_) -> albedo_protect.describe(reason)
  }
}

fn join_all(parts: List(Charlist)) -> Charlist {
  native_path.join_all(parts)
}

fn join(directory: Charlist, name: Charlist) -> Charlist {
  native_path.join(directory, name)
}

fn split(path: Charlist) -> List(Charlist) {
  native_path.split(path)
}

fn dirname(path: Charlist) -> Charlist {
  native_path.dirname(path)
}

fn basename(path: Charlist, extension: Charlist) -> Charlist {
  native_path.basename_without(path, extension)
}

fn basename_only(path: Charlist) -> Charlist {
  native_path.basename(path)
}

fn is_dir(path: Charlist) -> Bool {
  native_path.is_directory(path)
}

fn ensure_parent(path: Charlist) -> Result(Nil, albedo_file.WriteError) {
  native_path.make_parent(path)
}

fn del_dir_r(path: Charlist) -> Result(Nil, albedo_file.WriteError) {
  native_path.delete_tree(path)
}

fn make_link(
  existing: Charlist,
  new: Charlist,
) -> Result(Nil, albedo_file.WriteError) {
  native_path.make_link(existing, new)
}

fn make_symlink(
  existing: Charlist,
  new: Charlist,
) -> Result(Nil, albedo_file.WriteError) {
  native_path.make_symlink(existing, new)
}

type File

type Mode {
  Read
  Raw
  Binary
}

type SpawnOption {
  Priority(Level)
}

type Level {
  Low
}

type CodeKey {
  StorePins
  Cache
  Preloaded
  Warmed
}

type ApplicationKey {
  Applications
  IncludedApplications
  Modules
}

type BeamChunk {
  Imports
}

@external(erlang, "code", "get_path")
fn get_path() -> List(Charlist)

@external(erlang, "code", "set_path")
fn set_path(paths: List(Charlist)) -> Bool

@external(erlang, "code", "set_path")
fn set_path_cached(paths: List(Charlist), mode: Atom) -> Bool

@external(erlang, "code", "lib_dir")
fn lib_dir(app: Charlist) -> Charlist

@external(erlang, "code", "root_dir")
fn root_dir() -> Charlist

@external(erlang, "code", "where_is_file")
fn where_is_file(name: Charlist) -> Dynamic

@external(erlang, "code", "ensure_modules_loaded")
fn ensure_modules_loaded(modules: List(Atom)) -> Dynamic

@external(erlang, "beam_lib", "chunks")
fn beam_chunks(file: Charlist, chunks: List(BeamChunk)) -> Dynamic

@external(erlang, "application", "load")
fn load_application(app: Atom) -> Dynamic

@external(erlang, "application", "get_key")
fn get_key(app: Atom, key: ApplicationKey) -> Dynamic

@external(erlang, "unicode", "characters_to_list")
fn characters_to_list(text: String) -> Charlist

@external(erlang, "filelib", "wildcard")
fn wildcard(pattern: Charlist) -> List(Charlist)

@external(erlang, "file", "open")
fn open(path: Charlist, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "copy")
fn copy_raw(
  source: #(Charlist, List(Mode)),
  target: #(Charlist, List(Mode)),
) -> Result(Int, Dynamic)

@external(erlang, "lists", "prefix")
fn lists_prefix(prefix: Charlist, whole: Charlist) -> Bool

@external(erlang, "persistent_term", "put")
fn put_term(key: Key, value: a) -> Dynamic

@external(erlang, "persistent_term", "get")
fn get_term(key: Key, default: Dynamic) -> Dynamic

@external(erlang, "erlang", "spawn_opt")
fn spawn_opt(run: fn() -> Nil, options: List(SpawnOption)) -> process.Pid

@external(erlang, "erlang", "yield")
fn yield() -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_charlist(value: Dynamic) -> Charlist
