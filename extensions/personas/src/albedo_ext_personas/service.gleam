import albedo_ext_personas/catalog
import albedo_ext_personas/ledger
import albedo_ext_personas/parser
import albedo_ext_personas/reload
import albedo_sdk/compaction_prompt
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/personas
import albedo_sdk/storage as store
import albedo_web/etag
import albedo_wire/personas as wire
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/uri
import mist

fn failure(e: personas.Error) -> api.Failure {
  case e {
    personas.Invalid(s) -> api.invalid(s)
    personas.NotFound -> api.Failure(404, "not_found", "persona not found")
    personas.Storage(s) -> api.Failure(503, "storage_failed", s)
  }
}

fn validator(d: personas.Definition) -> String {
  etag.strong(json.to_string(personas.encode(d)))
}

fn detail(d: personas.Definition) -> response.Response(mist.ResponseData) {
  let encoded = json.to_string(personas.encode(d))
  api.raw(200, encoded)
  |> response.set_header("etag", etag.strong(encoded))
}

pub fn routes() -> api.Routes(extension.Daemon) {
  api.Routes("personas", fn(daemon, req, route, matched) {
    case route {
      router.ReloadPersonas -> handle_reload(daemon, matched)
      router.ListPersonas -> handle_list_items(daemon, matched)
      router.GetPersona(id) -> {
        use query <- result.try(api.decode_query(
          matched,
          params.decode_get_persona_query,
        ))
        read_item(daemon, id, query.workspace) |> result.map(detail)
      }
      router.ExportPersona(id) -> {
        use query <- result.try(api.decode_query(
          matched,
          params.decode_export_persona_query,
        ))
        read_item(daemon, id, query.workspace) |> result.map(export_item)
      }
      router.ImportPersona -> handle_import(daemon, req, matched)
      router.PreviewPersona(id) -> handle_preview_item(daemon, req, id, matched)
      router.SavePersona(id) -> handle_put_item(daemon, req, id, matched)
      router.DeletePersona(id) -> handle_delete_item(daemon, req, id, matched)
      _ -> Error(api.not_found())
    }
  })
}

fn scoped_url(route: router.Route, workspace: String) -> String {
  let base = router.path(route)
  case workspace {
    "" -> base
    _ -> base <> "?workspace=" <> uri.percent_encode(workspace)
  }
}

fn item_url(id: String, workspace: String) -> String {
  scoped_url(router.GetPersona(uri.percent_encode(id)), workspace)
}

fn emit_item_invalidation(
  daemon: extension.Daemon,
  id: String,
  workspace: String,
) -> Nil {
  daemon.invalidate(
    list.unique([
      item_url(id, workspace),
      item_url(id, ""),
      scoped_url(router.ListPersonas, workspace),
      router.path(router.ListPersonas),
    ]),
    [],
    True,
  )
}

fn handle_reload(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use input <- result.try(api.matched_schema(
    matched,
    wire.persona_reload_request_decoder(),
  ))
  let workspace = input.workspace
  use outcome <- result.try(
    reload.run(daemon.storage, daemon.home, workspace)
    |> result.map_error(failure),
  )
  case outcome.imported {
    [] -> Nil
    imported -> {
      let urls =
        list.flatten([
          list.map(imported, fn(item) { item_url(item.id, item.workspace) }),
          list.map(imported, fn(item) { item_url(item.id, "") }),
          list.map(imported, fn(item) {
            scoped_url(router.ListPersonas, item.workspace)
          }),
          [
            scoped_url(router.ListPersonas, workspace),
            router.path(router.ListPersonas),
          ],
        ])
        |> list.unique
      daemon.invalidate(urls, [], True)
    }
  }
  Ok(api.reply(
    200,
    wire.encode_persona_reload_result(wire.PersonaReloadResult(
      imported: list.map(outcome.imported, personas.wire_metadata),
      unchanged: outcome.unchanged,
      conflicts: list.map(outcome.conflicts, fn(item) {
        wire.PersonaReloadConflict(item.id, item.workspace, item.message)
      }),
      errors: list.map(outcome.errors, fn(item) {
        wire.PersonaReloadError(item.path, item.message)
      }),
    )),
  ))
}

fn handle_list_items(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_list_personas_query,
  ))
  use workspace <- result.try(api.workspace_key(query.workspace))
  use items <- result.try(
    store.snapshot(daemon.storage, fn(db) {
      ledger.list_metadata(db, workspace)
    })
    |> result.map_error(failure),
  )
  let body =
    wire.encode_persona_page(
      wire.PersonaPage(list.map(items, personas.wire_metadata)),
    )
  use _ <- result.try(catalog.budget(body) |> result.map_error(api.invalid))
  Ok(api.reply(200, body))
}

fn read_item(
  daemon: extension.Daemon,
  id: String,
  workspace: String,
) -> Result(personas.Definition, api.Failure) {
  use workspace <- result.try(api.workspace_key(workspace))
  store.snapshot(daemon.storage, fn(db) { ledger.get(db, workspace, id) })
  |> result.map_error(failure)
}

fn export_item(d: personas.Definition) -> response.Response(mist.ResponseData) {
  api.reply(
    200,
    wire.encode_persona_export(wire.PersonaExport(
      d.id <> ".md",
      parser.export(d),
    )),
  )
}

fn handle_import(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use input <- result.try(api.matched_schema(
    matched,
    wire.persona_import_decoder(),
  ))
  use d <- result.try(
    parser.load(daemon.home, input.workspace, input.path)
    |> result.map_error(api.invalid),
  )
  use _ <- result.try(catalog.validate(d) |> result.map_error(api.invalid))
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_import_persona_headers,
  ))
  use saved <- result.try(
    store.query(daemon.storage, fn(db) {
      use _ <- result.try(import_precondition(
        headers.if_match,
        headers.if_none_match,
        ledger.head(db, d.workspace, d.id),
      ))
      ledger.import_file(db, d)
      |> result.map_error(fn(message) { failure(personas.Storage(message)) })
    }),
  )
  emit_item_invalidation(daemon, saved.id, saved.workspace)
  Ok(detail(saved))
}

fn handle_preview_item(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  id: String,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(workspace, input) <- result.try(author_input(matched))
  let previous =
    store.snapshot(daemon.storage, fn(db) { ledger.head(db, workspace, id) })
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_preview_persona_headers,
  ))
  // Preview has no creation mode. Keep refusing conflicting conditionals.
  let check = case headers.if_match {
    None -> fn(_) { Ok(Nil) }
    Some(_) -> {
      let creation =
        request.get_header(req, "if-none-match") |> option.from_result
      import_precondition(headers.if_match, creation, _)
    }
  }
  use _ <- result.try(check(previous))
  use definition <- result.try(resolve_author(
    daemon.home,
    workspace,
    id,
    input,
    previous,
  ))
  // An observed validator also guards a source-base change during file reads.
  use _ <- result.try(
    check(
      store.snapshot(daemon.storage, fn(db) { ledger.head(db, workspace, id) }),
    ),
  )
  Ok(api.reply(
    200,
    wire.encode_persona_preview(wire.PersonaPreview(definition.instructions)),
  ))
}

fn handle_put_item(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  id: String,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use #(workspace, input) <- result.try(author_input(matched))
  let previous =
    store.snapshot(daemon.storage, fn(db) { ledger.head(db, workspace, id) })
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_save_persona_headers,
  ))
  let check = import_precondition(headers.if_match, headers.if_none_match, _)
  use _ <- result.try(check(previous))
  use definition <- result.try(resolve_author(
    daemon.home,
    workspace,
    id,
    input,
    previous,
  ))
  use saved <- result.try(
    store.query(daemon.storage, fn(db) {
      let current = ledger.head(db, workspace, id)
      use _ <- result.try(check(current))
      case current == previous {
        False ->
          Error(api.Failure(
            412,
            "precondition_failed",
            "persona changed while resolving includes",
          ))
        True -> ledger.save(db, definition) |> result.map_error(failure)
      }
    }),
  )
  emit_item_invalidation(daemon, saved.id, saved.workspace)
  Ok(detail(saved))
}

fn handle_delete_item(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  id: String,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_delete_persona_query,
  ))
  use workspace <- result.try(api.workspace_key(query.workspace))
  use _ <- result.try(
    store.query(daemon.storage, fn(db) {
      use d <- result.try(
        ledger.get_exact(db, workspace, id) |> result.map_error(failure),
      )
      use headers <- result.try(api.decode_headers(
        req,
        params.decode_delete_persona_headers,
      ))
      use _ <- result.try(api.check_match(headers.if_match, validator(d)))
      ledger.archive(db, workspace, id) |> result.map_error(failure)
    }),
  )
  emit_item_invalidation(daemon, id, workspace)
  Ok(api.no_content())
}

fn author_input(
  matched: api.Matched,
) -> Result(#(String, parser.Edit), api.Failure) {
  use input <- result.try(api.matched_schema(
    matched,
    wire.persona_write_decoder(),
  ))
  let compaction =
    option.flatten(input.compaction) |> option.map(compaction_prompt.from_wire)
  use _ <- result.try(case compaction {
    None -> Ok(Nil)
    Some(policy) ->
      compaction_prompt.validate(policy)
      |> result.replace_error(api.invalid("request fields have invalid values"))
  })
  Ok(#(
    input.workspace,
    parser.Edit(
      name: input.name,
      description: input.description,
      model: input.model,
      effort: input.effort,
      body: input.body,
      includes: input.includes,
      compaction:,
    ),
  ))
}

fn resolve_author(
  home: String,
  workspace: String,
  id: String,
  input: parser.Edit,
  current: Result(personas.Definition, personas.Error),
) -> Result(personas.Definition, api.Failure) {
  use source <- result.try(case current {
    Ok(current) -> Ok(current.source)
    Error(personas.NotFound) -> Ok(parser.source(home, workspace, id))
    Error(error) -> Error(failure(error))
  })
  use definition <- result.try(
    parser.edit(home, workspace, source, id, input)
    |> result.map_error(api.invalid),
  )
  use _ <- result.try(
    catalog.validate(definition) |> result.map_error(api.invalid),
  )
  Ok(definition)
}

fn import_precondition(
  if_match: Option(String),
  if_none_match: Option(String),
  current: Result(personas.Definition, personas.Error),
) -> Result(Nil, api.Failure) {
  case if_match, if_none_match {
    Some(_), Some(_) ->
      Error(api.invalid("supply exactly one persona precondition"))
    None, None ->
      Error(api.Failure(
        428,
        "precondition_required",
        "If-Match or If-None-Match is required",
      ))
    Some(observed), None -> {
      use d <- result.try(
        current
        |> result.map_error(fn(e) {
          case e {
            personas.NotFound ->
              api.Failure(412, "precondition_failed", "persona does not exist")
            _ -> failure(e)
          }
        }),
      )
      api.check_match(observed, validator(d))
    }
    None, Some(_) -> {
      case current {
        Error(personas.NotFound) -> Ok(Nil)
        Ok(d) if d.archived -> Ok(Nil)
        Ok(_) ->
          Error(api.Failure(
            412,
            "precondition_failed",
            "persona already exists",
          ))
        Error(e) -> Error(failure(e))
      }
    }
  }
}
