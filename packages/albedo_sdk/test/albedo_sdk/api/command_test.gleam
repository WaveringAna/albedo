//// Every catalog must disambiguate method collisions and reserved Python names.
//// This invariant covers arbitrary catalogs beyond the installed E2E commands.

import albedo_model as types
import albedo_property
import albedo_sdk/command.{Argument, Command, Data, ModelCall, Turn, UserCall}
import albedo_sdk/kernel
import albedo_sdk/letter
import albedo_sdk/queue
import albedo_sdk/selection
import albedo_sdk/storage
import gleam/dict
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleeunit/should
import qcheck

@external(erlang, "gleam_stdlib", "identity")
fn unused(value: a) -> b

fn demo() -> command.Command(command.Context) {
  Command(
    "/demo",
    "Demo",
    [Argument("arguments", "freeform", False, [])],
    True,
    True,
    False,
    None,
    fn(_context, caller, args) {
      let arguments = dict.get(args, "arguments") |> result.unwrap("")
      case caller {
        UserCall -> Ok(Turn("/demo " <> arguments, "turn " <> arguments, None))
        ModelCall -> Ok(Data(json.string("data " <> arguments)))
      }
    },
  )
}

pub fn method_names_are_mintable_and_collision_free_test() -> Nil {
  command.method_name("/model") |> should.equal("model")
  command.method_name("/fix-lint") |> should.equal("fix_lint")
  command.method_name("/skill:model") |> should.equal("skill_model")
  // A whole catalog disambiguates reserved names and collisions.
  let methods =
    command.method_names([
      demo(),
      Command("/skill:model", "", [], True, False, False, None, fn(_, _, _) {
        Ok(Data(json.string("")))
      }),
      Command("/skill-model", "", [], True, False, False, None, fn(_, _, _) {
        Ok(Data(json.string("")))
      }),
      Command("/catalog", "", [], True, False, False, None, fn(_, _, _) {
        Ok(Data(json.string("")))
      }),
      Command("/__init__", "", [], True, False, False, None, fn(_, _, _) {
        Ok(Data(json.string("")))
      }),
    ])
  dict.get(methods, "/skill:model")
  |> should.equal(Ok("skill_model"))
  dict.get(methods, "/skill-model")
  |> should.equal(Ok("skill_model2"))
  dict.get(methods, "/catalog") |> should.equal(Ok("catalog_"))
  dict.get(methods, "/__init__") |> should.equal(Ok("__init___"))
}

pub fn resource_command_is_argument_free_page_metadata_test() -> Nil {
  albedo_property.run(
    40,
    qcheck.tuple2(
      qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint()),
      qcheck.string_from(qcheck.printable_ascii_codepoint()),
    ),
    fn(pair) {
      let #(name, description) = pair
      let cmd = command.resource("/" <> name, description)
      assert cmd.name == "/" <> name
      assert cmd.description == description
      assert cmd.arguments == []
      assert !cmd.model_callable
      assert !cmd.user_turn
      assert cmd.page
      let ctx =
        command.Context(fn(_) { Ok(command.JsonState(json.null())) }, "s", fn() {
          Error(Nil)
        })
      let assert Error(_) = cmd.run(ctx, UserCall, dict.new())
      Nil
    },
  )
}

pub fn state_json_encodes_all_state_result_variants_test() -> Nil {
  let gen =
    qcheck.tuple4(
      qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint()),
      qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint()),
      qcheck.bool(),
      qcheck.option_from(
        qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint()),
      ),
    )
  albedo_property.run(40, gen, fn(sample) {
    let #(provider, model, is_chat, effort) = sample
    let protocol = case is_chat {
      True -> types.ChatCompletions
      False -> types.Responses
    }
    let selection = command.ModelSelection(provider, model, protocol, effort)
    let assert Ok(sel_json) =
      command.state_json(
        fn(_) { Ok(command.SelectedModel(selection)) },
        command.ModelGet,
      )
    assert sel_json == command.model_selection_json(selection)

    let assert Ok(reloaded_json) =
      command.state_json(
        fn(_) {
          Ok(
            command.CatalogsReloaded([
              #(provider, Ok(Nil)),
              #(model, Error("offline")),
            ]),
          )
        },
        command.ReloadCatalogs,
      )
    assert json.to_string(reloaded_json)
      == json.to_string(
        json.object([
          #("reloaded", json.array([provider], json.string)),
          #("failed", json.object([#(model, json.string("offline"))])),
        ]),
      )

    let item =
      queue.Item(
        id: "q1",
        kind: queue.kind(letter.Input(letter.Typed)),
        source: "chat",
        from: "you",
        sender: None,
        delivery: letter.NextTurn,
        text: "hi",
        text_truncated: False,
        editable: True,
        images: [],
        files: [],
        created_at: 1000,
        position: 0,
        attempts: 0,
        last_error: None,
      )
    let assert Ok(queued_json) =
      command.state_json(
        fn(_) { Ok(command.Queued([item], 1)) },
        command.QueueRead(10),
      )
    assert json.to_string(queued_json)
      == json.to_string(
        json.object([
          #("items", json.array([item], queue.item_json)),
          #("total", json.int(1)),
        ]),
      )

    let assert Ok(dropped_json) =
      command.state_json(
        fn(_) { Ok(command.QueueDropped(["q1"])) },
        command.QueueDrop(["q1"]),
      )
    assert json.to_string(dropped_json)
      == json.to_string(
        json.object([#("dropped", json.array(["q1"], json.string))]),
      )

    let job = kernel.Job("j1", Some(12), "echo", False, "command", None, 100)
    let assert Ok(jobs_json) =
      command.state_json(
        fn(_) { Ok(command.RunningJobs([job], Some(1))) },
        command.KernelJobs,
      )
    assert json.to_string(jobs_json)
      == json.to_string(json.object(kernel.jobs_fields([job], Some(1))))

    let assert Ok(attached_some) =
      command.state_json(
        fn(_) { Ok(command.AttachedKernel(Some(process.self()))) },
        command.KernelRead,
      )
    assert json.to_string(attached_some)
      == json.to_string(json.object([#("attached", json.bool(True))]))

    let assert Ok(attached_none) =
      command.state_json(
        fn(_) { Ok(command.AttachedKernel(None)) },
        command.KernelRead,
      )
    assert json.to_string(attached_none)
      == json.to_string(json.object([#("attached", json.bool(False))]))
    Nil
  })
}

pub fn bind_forwards_invocation_invalidate_and_state_test() -> Nil {
  let invalidated = process.new_subject()
  let declared =
    Command(
      "/ping",
      "ping",
      [],
      True,
      False,
      False,
      None,
      fn(inv: command.Invocation, _, _) {
        inv.invalidate(["/sessions/" <> inv.session], [inv.session], False)
        command.state_json(inv.state, command.ModelGet)
        |> result.map(Data)
        |> result.map_error(command.state_error_text)
      },
    )
  let dummy_selection =
    selection.Selection(
      enabled_by_default: fn(_) { False },
      session_allows: fn(_, _, _) { False },
      raised_caps: fn() { [] },
      raise_cap: fn(_, _) { Ok(Nil) },
    )
  let dummy_storage: storage.Storage = unused(Nil)
  let bound =
    command.bind(declared, fn(ctx: command.Context) {
      command.Invocation(
        ctx.state,
        ctx.session,
        dummy_storage,
        dummy_selection,
        fn(urls, sessions, dirty) {
          process.send(invalidated, #(urls, sessions, dirty))
        },
        fn() { Error(Nil) },
      )
    })
  let ctx =
    command.Context(
      fn(_) { Ok(command.JsonState(json.string("ok"))) },
      "s1",
      fn() { Error(Nil) },
    )
  let assert Ok(Data(value)) = bound.run(ctx, ModelCall, dict.new())
  assert value == json.string("ok")
  assert process.receive(invalidated, 0)
    == Ok(#(["/sessions/s1"], ["s1"], False))
}
