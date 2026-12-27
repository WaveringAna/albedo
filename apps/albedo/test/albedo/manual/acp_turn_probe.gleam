//// Live: one whole agent turn, with a real python kernel behind the MCP
//// listener. gleam run -m albedo/manual/acp_turn_probe
////
//// Spends the signed-in account's quota. It runs `agy acp`, gives it this
//// process's MCP address and a system prompt append, and drives the turn
//// with `driver.run`, printing every row the turn would store and every
//// event it would show. No session actor is involved.
//// `ALBEDO_PROBE_PROMPT` replaces the prompt, to try a cell that shows a clip.

import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/connection
import albedo/agent/acp_client/driver
import albedo/agent/acp_client/prompt
import albedo/agent/acp_client/wire
import albedo/agent/model_loop/tool_step.{ToolStep}
import albedo/http/connections/http_agent_mcp
import albedo/lifecycle/host_install
import albedo/lifecycle/lifecycle
import albedo/observation/events as view
import albedo/runtime
import albedo/session/session_fixture
import albedo_env
import albedo_model as types
import albedo_ports
import albedo_sdk/transcript
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import mist

pub fn main() -> Nil {
  host_install.install()
  let workspace = "/tmp"
  let assert Ok(host) = runtime.start(":memory:")
  session_fixture.initialise(host)
  session_fixture.create(host, "probe", workspace)
  let assert Ok(prepared) = runtime.prepare_session(host, "probe", workspace)
  let assert Ok(kernel) = runtime.open_session(host, "probe", workspace)

  let assert Ok(port) = lifecycle.free_port()
  let assert Ok(_) =
    mist.new(http_agent_mcp.route)
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.start
  bridge.publish(port)
  let token = "probe-token"
  let assert Ok(address) = bridge.address(token)

  let assert Ok(executable) = albedo_ports.find_executable("agy")
  let assert Ok(agent) =
    connection.start(
      connection.Launch(executable, ["acp"], [], workspace),
      process.self(),
      process.new_subject(),
    )
  let assert Ok(initialized) =
    connection.call(agent, wire.initialize_method, wire.initialize("probe"))
    |> connection.await(30_000)
  let assert Ok(about) = decode.run(initialized, wire.agent())
  io.println("agent: " <> about.name <> " " <> about.version)
  let assert Ok(opened) =
    connection.call(
      agent,
      wire.new_session_method,
      wire.new_session(
        workspace,
        [wire.HttpMcp("albedo", address, [])],
        Some(
          "You are driven by the albedo harness. Its python tool is on the MCP server named albedo: call it with call_mcp_tool, ServerName albedo, ToolName python, Arguments {\"code\": \"...\"}. Use it for all computation.",
        ),
      ),
    )
    |> connection.await(60_000)
  let assert Ok(wire.Opened(conversation, _)) =
    decode.run(opened, wire.opened())
  let _fast =
    connection.call(
      agent,
      wire.set_option_method,
      wire.set_option(conversation, "model", "gemini-4-hydrogen"),
    )
    |> connection.await(30_000)

  let outcome =
    driver.run(
      driver.AgentTurn(
        agent:,
        conversation:,
        token:,
        server: "albedo",
        model: "gemini-4-hydrogen",
        takes: prompt.takes(about),
        text_bytes: Some(prompt.antigravity_text_bytes),
        steers: about.steers,
        result_pictures: True,
        prompt: [
          wire.Text(case albedo_env.get("ALBEDO_PROBE_PROMPT") {
            "" ->
              "Use the albedo python tool to compute 6*7 with print, then tell me the number in one short sentence."
            asked -> asked
          }),
        ],
        tools: ToolStep(
          host:,
          prepared:,
          acquire: fn() { Ok(kernel) },
          images: types.ImageLimits(
            ..types.any_images,
            media: types.gemini_clips,
          ),
          generation: "gen",
          run_id: "run-1",
          progress_running: fn(_, _, _, _, name) {
            io.println("running: " <> name)
            True
          },
          progress_finish: fn(id) { io.println("finished: " <> id) },
          commit: fn(inputs, stage, _thought, tool, follow) {
            io.println(
              "row "
              <> string.inspect(stage)
              <> " "
              <> string.slice(string.inspect(inputs), 0, 600)
              <> " tool="
              <> string.inspect(tool)
              <> " phase="
              <> string.inspect(follow.phase)
              <> " usage="
              <> string.inspect(follow.usage),
            )
            Ok(
              list.index_map(inputs, fn(input, index) {
                transcript.Entry(
                  input,
                  Some(1),
                  None,
                  None,
                  Some(transcript.SourceRef("s", index + 1)),
                  None,
                  True,
                )
              }),
            )
          },
          publish: fn(event) {
            case event {
              view.Text(_, id, text) ->
                io.println("text " <> id <> ": " <> text)
              view.Thinking(_, _, text, _) -> io.println("thinking: " <> text)
              view.Tool(call, output, _, _, failed) ->
                io.println(
                  "tool "
                  <> call.name
                  <> " failed="
                  <> string.inspect(failed)
                  <> ": "
                  <> string.slice(output, 0, 300),
                )
              other ->
                io.println(
                  "event " <> string.slice(string.inspect(other), 0, 80),
                )
            }
            True
          },
        ),
        taken: fn() { Nil },
        recorded: fn(_, _, _) { option.None },
        context: fn(_, _) { Nil },
        options: fn(_) { Nil },
        doubted: fn(_) { Nil },
        permit: driver.allow_once,
        refresh: fn() { Ok(driver.Steady) },
        stopping: fn(_, _) { Ok([]) },
        quieted: fn() { False },
        waits: fn() { False },
        unquiet: fn() { Nil },
        drain_steering: fn(_) { Ok(#(1, [])) },
      ),
    )
  io.println("outcome: " <> string.inspect(outcome))
  connection.close(agent)
  runtime.stop(host)
}
