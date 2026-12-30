//// One agent turn against a Python peer that plays an ACP agent: what the
//// turn stores and shows, in order, for text, the agent's own tools, python
//// over the bridge, steering, a permission request, and each way a turn ends.

import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/connection.{type Connection}
import albedo/agent/acp_client/driver
import albedo/agent/acp_client/prompt
import albedo/agent/acp_client/wire
import albedo/agent/model_loop/loop
import albedo/agent/model_loop/tool_step.{ToolStep}
import albedo/observation/events as view
import albedo/records/history/conversation
import albedo/records/turn
import albedo/records/usage/usage
import albedo/runtime
import albedo/session/session_fixture
import albedo_model as types
import albedo_ports/subprocess
import albedo_property/poll
import albedo_sdk/transcript
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

const peer =
  "
import json, sys
def send(message):
    sys.stdout.write(json.dumps(message) + '\\n')
    sys.stdout.flush()
def update(body):
    send({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': 'conv', 'update': body}})
def chunk(text):
    update({'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': text}})
def done(i, reason='end_turn'):
    send({'jsonrpc': '2.0', 'id': i, 'result': {'stopReason': reason, 'usage': {'inputTokens': 10, 'outputTokens': 2, 'cachedReadTokens': 5, 'cachedWriteTokens': 0, 'thoughtTokens': 1}}})
def read():
    return json.loads(sys.stdin.readline())
def gather(count):
    got = {}
    for _ in range(count):
        m = read()
        got[m.get('method')] = m
    return got
mcp = {'ServerName': 'albedo', 'ToolName': 'python', 'Arguments': {'code': '1'}}
while True:
    line = sys.stdin.readline()
    if not line:
        break
    m = json.loads(line)
    if m.get('method') != 'session/prompt':
        continue
    i, text = m['id'], m['params']['prompt'][0]['text']
    if text == 'plain':
        update({'sessionUpdate': 'agent_thought_chunk', 'content': {'type': 'text', 'text': 'hm'}})
        chunk('hel')
        chunk('lo')
        update({'sessionUpdate': 'usage_update', 'used': 1200, 'size': 4000})
        done(i)
    elif text == 'tool':
        chunk('looking')
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c1', 'name': 'read_file', 'title': 'Read a.txt', 'kind': 'read', 'status': 'in_progress', 'rawInput': {'path': 'a.txt'}})
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c1', 'status': 'completed', 'rawOutput': 'contents'})
        chunk('done')
        done(i)
    elif text == 'python':
        chunk('running')
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c2', 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': mcp})
        read()
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c2', 'name': 'call_mcp_tool', 'status': 'completed', 'rawInput': mcp, 'rawOutput': 'x'})
        done(i)
    elif text == 'python as omp':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c10', 'name': 'mcp__albedo_python', 'title': 'mcp__albedo_python', 'kind': 'other', 'status': 'pending', 'rawInput': {'code': '1'}})
        read()
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c10', 'status': 'completed', 'rawOutput': {'content': []}})
        done(i)
    elif text == 'python by title':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c11', 'title': 'mcp_albedo.python', 'kind': 'other', 'status': 'in_progress', 'rawInput': {'code': '1'}})
        read()
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c11', 'kind': 'other', 'status': 'completed'})
        done(i)
    elif text == 'fails':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c12', 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': mcp})
        told = read()
        done(i, 'cancelled' if told.get('method') == 'session/cancel' else 'end_turn')
    elif text == 'steers':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c14', 'name': 'run_command', 'status': 'in_progress', 'rawInput': {'cmd': 'ls'}})
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c14', 'status': 'completed', 'rawOutput': 'ok'})
        more = read()
        send({'jsonrpc': '2.0', 'id': more['id'], 'result': {'outcome': 'injected', 'queue': 'steering'}})
        chunk(more['method'] + ': ' + more['params']['prompt'][0]['text'])
        done(i)
    elif text == 'steers when idle':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c15', 'name': 'run_command', 'status': 'in_progress', 'rawInput': {'cmd': 'ls'}})
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c15', 'status': 'completed', 'rawOutput': 'ok'})
        more = read()
        send({'jsonrpc': '2.0', 'id': more['id'], 'result': {'outcome': 'promptRequired', 'queue': 'steering'}})
        done(i)
        later = read()
        chunk(later['method'] + ': ' + later['params']['prompt'][0]['text'])
        done(later['id'])
    elif text == 'one at a time':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c13', 'name': 'run_command', 'status': 'in_progress', 'rawInput': {'cmd': 'ls'}})
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c13', 'status': 'completed', 'rawOutput': 'ok'})
        early = read()
        send({'jsonrpc': '2.0', 'id': early['id'], 'error': {'code': -32603, 'message': 'A turn is already running'}})
        chunk('first')
        done(i)
        later = read()
        chunk('then heard: ' + later['params']['prompt'][0]['text'])
        done(later['id'])
    elif text == 'refused':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c9', 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': mcp})
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c9', 'name': 'call_mcp_tool', 'status': 'failed', 'rawInput': mcp, 'rawOutput': 'tool python is not enabled for server albedo'})
        chunk('it was refused')
        done(i)
    elif text == 'quiet':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c5', 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': mcp})
        got = gather(2)
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c5', 'name': 'call_mcp_tool', 'status': 'completed', 'rawInput': mcp, 'rawOutput': 'x'})
        chunk('noted, and nothing more to say')
        done(i, 'cancelled' if 'session/cancel' in got else 'end_turn')
    elif text == 'quiet as it waits':
        for n in ('c16', 'c17'):
            update({'sessionUpdate': 'tool_call', 'toolCallId': n, 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': mcp})
        got = gather(3)
        done(i, 'cancelled' if 'session/cancel' in got else 'end_turn')
    elif text == 'quiet then asked':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c6', 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': mcp})
        steer = gather(2)['session/prompt']
        done(i)
        chunk('heard: ' + steer['params']['prompt'][0]['text'])
        done(steer['id'])
    elif text == 'reset':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c7', 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': mcp})
        asked = read()
        send({'jsonrpc': '2.0', 'id': asked['id'], 'result': {}})
        update({'sessionUpdate': 'config_option_update', 'configOptions': [{'id': 'model', 'name': 'Model', 'currentValue': asked['params']['value'], 'options': []}]})
        read()
        chunk('on ' + asked['params']['value'])
        done(i)
    elif text == 'leave':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c8', 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': mcp})
        got = gather(2)
        chunk('still talking')
        done(i, 'cancelled' if 'session/cancel' in got else 'end_turn')
    elif text == 'held':
        chunk('first')
        done(i)
        more = read()
        chunk('then ' + more['params']['prompt'][0]['text'])
        done(more['id'])
    elif text == 'steer':
        update({'sessionUpdate': 'tool_call', 'toolCallId': 'c3', 'name': 'run_command', 'status': 'in_progress', 'rawInput': {'cmd': 'ls'}})
        update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'c3', 'status': 'failed', 'rawOutput': 'no'})
        steer = read()
        done(i)
        chunk('heard: ' + steer['params']['prompt'][0]['text'])
        done(steer['id'])
    elif text == 'ask':
        send({'jsonrpc': '2.0', 'id': 'p1', 'method': 'session/request_permission', 'params': {'sessionId': 'conv', 'toolCall': {'toolCallId': 'c4', 'title': 'Run ls'}, 'options': [{'optionId': 'always', 'name': 'Always', 'kind': 'allow_always'}, {'optionId': 'once', 'name': 'Once', 'kind': 'allow_once'}]}})
        chunk('chose ' + read()['result']['outcome']['optionId'])
        done(i)
    elif text == 'wait':
        chunk('working')
        read()
        done(i, 'cancelled')
    elif text.startswith('split'):
        parts = [m]
        while not parts[-1]['params']['prompt'][-1]['text'].endswith('c' * 40):
            later = read()
            send({'jsonrpc': '2.0', 'id': parts[-1]['id'], 'result': {'stopReason': 'end_turn'}})
            parts.append(later)
        whole = ''.join(p['params']['prompt'][0]['text'] for p in parts) == text[:6] + 'a' * 40 + '\\n' + 'b' * 40 + '\\n' + 'c' * 40
        told = sum(1 for p in parts[:-1] if 'continues in the next one' in p['params']['prompt'][-1]['text'])
        chunk('%d prompts, whole %s, %d continued' % (len(parts), whole, told))
        done(parts[-1]['id'])
    elif text == 'long':
        done(i, 'max_tokens')
    elif text == 'refuse':
        send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32000, 'message': 'out of quota'}})
    elif text == 'broken':
        chunk('\\n⚠ failed to construct executor: no such tool\\n')
        done(i)
    elif text == 'exit':
        chunk('bye')
        sys.exit(2)
"

type Scene {
  Scene(host: runtime.Runtime, agent: Connection, log: Subject(String))
}

fn scene() -> Scene {
  let assert Ok(python) = subprocess.on_path("python3")
  let assert Ok(agent) =
    connection.start(
      connection.Launch(python, ["-c", peer], [], "/"),
      process.self(),
      process.new_subject(),
    )
  let assert Ok(host) = runtime.start(":memory:")
  session_fixture.initialise(host)
  session_fixture.create(host, "s", "/tmp")
  Scene(host, agent, process.new_subject())
}

fn close(scene: Scene) -> Nil {
  connection.close(scene.agent)
  runtime.stop(scene.host)
}

fn steered(input: types.Input) -> transcript.Entry {
  transcript.Entry(
    input,
    Some(1),
    None,
    None,
    Some(transcript.SourceRef("s", 1)),
    None,
    True,
  )
}

/// Runs one turn in this process and answers its result and what it logged.
fn play(
  scene: Scene,
  prompt: String,
  steering: List(#(transcript.Entry, Bool)),
) -> #(Result(driver.Ended, loop.Failure), List(String)) {
  let Scene(host, agent, log) = scene
  let assert Ok(prepared) = runtime.prepare_session(host, "s", "/tmp")
  let steers = process.new_subject()
  process.send(steers, steering)
  // The number of the cell that ends the turn counts down to it, and stays
  // at 0 until the turn goes on.
  let ends = process.new_subject()
  process.send(ends, case prompt {
    "quiet as it waits" -> 2
    "quiet" | "quiet then asked" -> 1
    _ -> -1
  })
  let ending = fn(change) {
    let assert Ok(left) = process.receive(ends, 0)
    process.send(ends, change(left))
    left == 0
  }
  let result =
    driver.run(driver.AgentTurn(
      agent:,
      conversation: "conv",
      token: "tok",
      server: "albedo",
      model: "peer",
      takes: prompt.Takes(False, False, False),
      // Every other scene's prompts are shorter than this.
      text_bytes: Some(64),
      steers: string.starts_with(prompt, "steers"),
      result_pictures: !string.contains(prompt, "pictures apart"),
      prompt: [wire.Text(prompt)],
      tools: ToolStep(
        host:,
        prepared:,
        acquire: fn() {
          let _ = ending(fn(left) { left - 1 })
          Error("no kernel here")
        },
        images: types.any_images,
        generation: "gen",
        run_id: "run-1",
        progress_running: fn(_, _, _, _, name) {
          process.send(log, "running:" <> name)
          True
        },
        progress_finish: fn(id) { process.send(log, "finished:" <> id) },
        commit: fn(inputs, stage, _thought, tool, follow) {
          list.each(inputs, fn(input) {
            process.send(log, row(input, stage, tool, follow))
          })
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
          process.send(log, shown(event))
          True
        },
      ),
      taken: fn() { process.send(log, "taken") },
      recorded: fn(asked_ms, answered_ms, report: wire.Usage) {
        let used = wire.reported(report)
        process.send(
          log,
          "request:"
            <> int.to_string(used.input_tokens)
            <> "/"
            <> int.to_string(used.output_tokens)
            <> case answered_ms >= asked_ms {
            True -> ""
            False -> " answered before it was asked"
          },
        )
        Some(7)
      },
      context: fn(used, size) {
        process.send(
          log,
          "context:" <> int.to_string(used) <> "/" <> int.to_string(size),
        )
      },
      options: fn(options) {
        process.send(
          log,
          "options:"
            <> string.join(
            list.map(options, fn(option) { option.id <> "=" <> option.current }),
            ",",
          ),
        )
      },
      doubted: fn(option) { process.send(log, "doubted:" <> option) },
      permit: driver.allow_once,
      refresh: fn() {
        case prompt {
          "reset" ->
            Ok(driver.Reset([#("model", "large")], Some("switched to large")))
          "leave" -> Ok(driver.Gone)
          "fails" -> Error("the session went away")
          _ -> Ok(driver.Steady)
        }
      },
      stopping: fn(reply, held) {
        process.send(log, "stopping:" <> reply <> ":" <> int.to_string(held))
        Ok(case prompt, held {
          "held", 0 -> [types.User("keep going")]
          _, _ -> []
        })
      },
      quieted: fn() { ending(fn(left) { left }) },
      waits: fn() { prompt == "quiet as it waits" },
      unquiet: fn() {
        let _ = ending(fn(_) { -1 })
        process.send(log, "unquiet")
      },
      // The session answers a step that takes no riders with the rows
      // that ask for an answer, and leaves the others waiting.
      drain_steering: fn(riders) {
        case process.receive(steers, 0) {
          Ok(joined) -> {
            let #(riding, asking) =
              list.partition(joined, fn(row: #(transcript.Entry, Bool)) {
                row.1
              })
            case riders, riding {
              True, _ | False, [] -> Nil
              False, _ -> process.send(steers, riding)
            }
            Ok(
              #(2, case riders {
                True -> joined
                False -> asking
              }),
            )
          }
          Error(Nil) -> Ok(#(2, []))
        }
      },
    ))
  #(result, drain(log, []))
}

fn drain(log: Subject(String), seen: List(String)) -> List(String) {
  case process.receive(log, 0) {
    Ok(entry) -> drain(log, [entry, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

fn row(
  input: types.Input,
  stage: conversation.Stage,
  tool: Option(conversation.ToolIdentity),
  follow: conversation.Follow,
) -> String {
  let text = fn(name) {
    decode.optional_field(name, "", decode.string, decode.success)
  }
  let body = case input {
    types.User(said) -> "user:" <> said
    types.ToolOutput(_, output, _) -> "output:" <> output
    types.Replay(item) ->
      case types.replay_has(item, "call_id") {
        True ->
          "call:"
          <> seen(types.inspect_item(item, text("name")))
          <> ":"
          <> seen(types.inspect_item(item, text("arguments")))
        False ->
          "assistant:"
          <> seen(types.inspect_item(item, text("content")))
          <> "|"
          <> seen(types.inspect_item(item, text("reasoning_content")))
      }
    _ -> "other"
  }
  string.inspect(stage)
  <> " "
  <> body
  <> case follow.phase {
    Some(phase) -> " phase=" <> phase
    None -> ""
  }
  <> case follow.usage {
    // The conversation's size, when the agent reported one this turn.
    Some(usage.Metadata(tokens: Some(tokens), size: Some(_), ..)) ->
      " usage=" <> int.to_string(tokens.prompt_tokens)
    Some(_) -> " usage"
    None -> ""
  }
  <> case tool {
    Some(conversation.ToolIdentity(_, title, failed)) ->
      " tool=" <> option.unwrap(title, "") <> "/" <> string.inspect(failed)
    None -> ""
  }
}

fn seen(read: Result(String, List(decode.DecodeError))) -> String {
  let assert Ok(text) = read
  text
}

fn shown(event: view.Event) -> String {
  case event {
    view.ProviderStarted -> "started"
    view.Responding -> "responding"
    view.Text(_, id, text) -> "text@" <> id <> ":" <> text
    view.Thinking(_, _, text, _) -> "thinking:" <> text
    view.Tool(call, output, _, _, failed) ->
      "tool:" <> call.name <> "=" <> output <> "/" <> string.inspect(failed)
    _ -> "event"
  }
}

pub fn a_connection_lost_before_the_turn_starts_fails_the_turn_test() -> Nil {
  let scene = scene()
  let down = process.monitor(connection.pid(scene.agent))
  connection.close(scene.agent)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(down, fn(_) { Nil })
    |> process.selector_receive(2000)
  let assert #(Error(loop.RunFailed(_)), _) = play(scene, "plain", [])
  close(scene)
}

pub fn a_turn_stores_and_shows_what_the_agent_reports_in_order_test() -> Nil {
  let scene = scene()

  // Text and thinking stream live, then become one final stored message.
  // The reply is what the turn answers, for an input that asked for one
  // outside the transcript.
  assert play(scene, "plain", [])
    == #(Ok(driver.Finished(Some("hello"))), [
      "started", "taken", "responding", "thinking:hm", "text@run-1:0:0:0:hel",
      "text@run-1:0:0:0:lo", "context:1200/4000", "request:15/2",
      "Idle assistant:hello|hm phase=final usage=1200", "stopping:hello:0",
    ])

  // The agent's own tool: text before it is stored first, then the call and
  // its result, and the answer after it is a new message.
  assert play(scene, "tool", [])
    == #(Ok(driver.Finished(Some("done"))), [
      "started", "taken", "responding", "text@run-1:0:0:0:looking",
      "Tool assistant:looking| phase=commentary", "running:read_file",
      "finished:gen:run-1:1:1:0", "Tool call:read_file:{\"path\":\"a.txt\"}",
      "Tool output:contents tool=Read a.txt/False",
      "tool:read_file=contents/False", "text@run-1:2:0:0:done", "request:15/2",
      "Idle assistant:done| phase=final usage", "stopping:done:0",
    ])

  // A python call the agent refuses itself never reaches albedo, so the
  // agent's report of it is all there is to store and show.
  assert play(scene, "refused", [])
    == #(Ok(driver.Finished(Some("it was refused"))), [
      "started", "taken", "running:call_mcp_tool", "finished:gen:run-1:0:1:0",
      "Tool call:call_mcp_tool:{\"Arguments\":{\"code\":\"1\"},\"ServerName\":\"albedo\",\"ToolName\":\"python\"}",
      "Tool output:tool python is not enabled for server albedo tool=/True",
      "tool:call_mcp_tool=tool python is not enabled for server albedo/True",
      "text@run-1:1:0:0:it was refused", "request:15/2",
      "Idle assistant:it was refused| phase=final usage",
      "stopping:it was refused:0",
    ])

  // A permission request is answered with the once-only option.
  let assert #(Ok(driver.Finished(Some("chose once"))), log) =
    play(scene, "ask", [])
  assert list.contains(log, "text@run-1:0:0:0:chose once")

  // A `Stopping` hook that adds something keeps the turn going: the answer
  // so far is stored, and what the hook added is the agent's next prompt.
  // The turn answers with the last reply.
  let assert #(Ok(driver.Finished(Some("then keep going"))), log) =
    play(scene, "held", [])
  assert list.drop(log, 3)
    == [
      "text@run-1:0:0:0:first", "request:15/2",
      "Idle assistant:first| phase=final usage", "stopping:first:0", "unquiet",
      "text@run-1:1:0:0:then keep going", "request:15/2",
      "Idle assistant:then keep going| phase=final usage",
      "stopping:then keep going:1",
    ]

  // Steering that arrives during a tool becomes a second prompt, and the
  // first prompt's early answer does not end the turn: it is one request
  // more.
  let assert #(Ok(driver.Finished(Some("heard: also this"))), log) =
    play(scene, "steer", [
      #(steered(types.User("a note")), True),
      #(steered(types.User("also this")), False),
    ])
  assert log
    == [
      "started", "taken", "running:run_command", "finished:gen:run-1:0:1:0",
      "Tool call:run_command:{\"cmd\":\"ls\"}", "Tool output:no tool=/True",
      "tool:run_command=no/True", "request:15/2",
      "text@run-1:1:0:0:heard: also this", "request:15/2",
      "Idle assistant:heard: also this| phase=final usage",
      "stopping:heard: also this:0",
    ]
  close(scene)
}

// A prompt with more text than the agent takes in one goes as several, each
// after the first sent once the agent answered the one before, and the
// last one's answer is the turn's.
pub fn a_prompt_longer_than_the_agent_takes_goes_as_several_test() -> Nil {
  let scene = scene()
  let line = fn(letter) { string.repeat(letter, 40) }
  let assert #(Ok(driver.Finished(Some(answer))), log) =
    play(
      scene,
      "split\n" <> line("a") <> "\n" <> line("b") <> "\n" <> line("c"),
      [],
    )
  assert answer == "3 prompts, whole True, 2 continued"
  // The earlier prompts were answered with no usage, so they are no
  // requests of their own.
  assert list.filter(log, string.starts_with(_, "request:")) == ["request:15/2"]
  close(scene)
}

pub fn a_python_call_over_the_bridge_is_stored_once_by_the_turn_test() -> Nil {
  let scene = scene()
  let caller =
    process.spawn(fn() {
      process.send(scene.log, "served:" <> served())
      connection.notify(scene.agent, "test/continue", json.null())
    })
  // A note that joined the turn while the call ran is read with its result,
  // and is no prompt: the peer here would answer one with an error. The
  // agent says nothing after the call, so the turn has no reply to give.
  let assert #(Ok(driver.Finished(None)), log) =
    play(scene, "python", [#(steered(types.User("the kernel restarted")), True)])
  assert !process.is_alive(caller)
  // The prompt's request is recorded as the turn ends, the served line as
  // the caller wakes: either may come first.
  assert list.contains(log, "request:15/2")
  assert list.contains(log, "stopping::0")
  let log =
    list.filter(log, fn(entry) {
      entry != "request:15/2" && entry != "stopping::0"
    })
  // The kernel is refused here, so the result is the refusal the model
  // would read; the agent's own report of the same call stores nothing.
  let assert [
    "started",
    "taken",
    "responding",
    "text@run-1:0:0:0:running",
    "Tool assistant:running| phase=commentary",
    "Tool call:python:{\"code\":\"1\"}",
    "running:python",
    "finished:" <> _,
    "Tool output:" <> output,
    "tool:python=" <> _,
    "served:" <> text,
  ] = log
  assert string.contains(output, "no kernel here")
  assert !string.contains(output, "the kernel restarted")
  assert string.contains(text, "no kernel here")
  assert string.ends_with(text, "\n\nthe kernel restarted")
  assert bridge.python("tok", "{}") == bridge.NoTurn
  close(scene)
}

// An agent that steers, as `omp` does, is given words that join a turn
// through its own method, since a second prompt would cancel the first and
// a tool call in flight. The first prompt's answer then ends the turn. An
// agent that says no turn is running is sent the words as a prompt.
pub fn an_agent_that_steers_takes_words_into_its_turn_test() -> Nil {
  let scene = scene()
  let also = [#(steered(types.User("also this")), False)]
  let assert #(Ok(driver.Finished(Some(answer))), log) =
    play(scene, "steers", also)
  assert answer == "_session/steering: also this"
  assert list.filter(log, string.starts_with(_, "request:")) == ["request:15/2"]
  let assert #(Ok(driver.Finished(Some(answer))), _) =
    play(scene, "steers when idle", also)
  assert answer == "session/prompt: also this"
  close(scene)
}

// An agent that takes one prompt at a time refuses words sent while it
// works. They are no failure of the turn: they go as its next prompt once
// the first is answered, and that answer is the turn's.
pub fn a_prompt_refused_mid_turn_waits_for_the_first_answer_test() -> Nil {
  let scene = scene()
  let assert #(Ok(driver.Finished(Some("then heard: also this"))), log) =
    play(scene, "one at a time", [#(steered(types.User("also this")), False)])
  assert list.contains(log, "Idle assistant:first| phase=final usage")
  assert list.contains(
    log,
    "Idle assistant:then heard: also this| phase=final usage",
  )
  close(scene)
}

// Each agent has its own name for albedo's python tool, and most name a
// call only when they announce it. The bridge stores the call, so none of
// their reports of it is stored as a tool of the agent's own.
pub fn other_agents_names_for_the_python_call_store_it_once_test() -> Nil {
  let scene = scene()
  list.each(["python as omp", "python by title"], fn(spoken) {
    let caller =
      process.spawn(fn() {
        let _ = served()
        connection.notify(scene.agent, "test/continue", json.null())
      })
    let assert #(Ok(driver.Finished(None)), log) = play(scene, spoken, [])
    assert !process.is_alive(caller)
    assert list.filter(log, string.starts_with(_, "Tool call:"))
      == ["Tool call:python:{\"code\":\"1\"}"]
    assert list.filter(log, string.starts_with(_, "running:"))
      == ["running:python"]
  })
  close(scene)
}

// A turn that fails while its cell's result is on its way leaves the agent
// waiting for that result. It is told to stop, and the answer it then gives
// is recorded as the prompt's request.
pub fn a_turn_that_fails_as_a_call_is_served_stops_the_agent_test() -> Nil {
  let scene = scene()
  process.spawn(fn() { served() })
  let assert #(Error(loop.RunFailed("the session went away")), log) =
    play(scene, "fails", [])
  assert list.contains(log, "request:15/2")
  assert bridge.python("tok", "{}") == bridge.NoTurn
  close(scene)
}

pub fn a_cell_that_ends_the_turn_stops_the_agent_and_keeps_nothing_after_test() -> Nil {
  let scene = scene()
  let call = fn() {
    process.spawn(fn() {
      let _ = served()
      connection.notify(scene.agent, "test/continue", json.null())
    })
  }
  // The agent is cancelled as it reads the cell's result. What it wrote
  // after is not stored or given as the turn's reply, and the turn ends
  // finished, not failed.
  call()
  let assert #(Ok(driver.Finished(None)), log) = play(scene, "quiet", [])
  assert !list.any(log, string.contains(_, "nothing more to say"))
  assert list.last(log) == Ok("request:15/2")
  // Words that ask for an answer keep the turn going, and clear the quiet.
  call()
  let assert #(Ok(driver.Finished(Some("heard: one more thing"))), log) =
    play(scene, "quiet then asked", [
      #(steered(types.User("one more thing")), False),
    ])
  assert list.contains(log, "unquiet")
  assert list.contains(
    log,
    "Idle assistant:heard: one more thing| phase=final usage",
  )
  close(scene)
}

// A cell that asks a blocking question ends the turn even beside a cell whose
// output, here its failure, the agent has not read. Both cells run.
pub fn a_turn_that_waits_for_an_answer_ends_over_unread_output_test() -> Nil {
  let scene = scene()
  list.each([1, 2], fn(_) {
    process.spawn(fn() {
      let _ = served()
      connection.notify(scene.agent, "test/continue", json.null())
    })
  })
  let assert #(Ok(driver.Finished(None)), log) =
    play(scene, "quiet as it waits", [])
  assert list.count(log, string.starts_with(_, "Tool call:")) == 2
  assert !list.contains(log, "unquiet")
  close(scene)
}

pub fn a_request_boundary_follows_the_session_s_settings_test() -> Nil {
  let scene = scene()
  let call = fn() {
    process.spawn(fn() {
      process.send(scene.log, "served:" <> served())
      connection.notify(scene.agent, "test/continue", json.null())
    })
  }
  // A model the session switched to is set on the conversation before the
  // agent reads the result, which carries the session's note of it.
  call()
  let assert #(Ok(driver.Finished(Some("on large"))), log) =
    play(scene, "reset", [])
  let assert Ok("served:" <> read) =
    list.find(log, string.starts_with(_, "served:"))
  assert string.ends_with(read, "\n\nswitched to large")
  assert list.contains(log, "Idle assistant:on large| phase=final usage")
  // The answer to that request is not waited for, so whoever keeps the
  // conversation's options is told the model is in doubt, and then what
  // the agent reports it to be.
  assert list.filter(log, fn(entry) {
      string.starts_with(entry, "doubted:")
      || string.starts_with(entry, "options:")
    })
    == ["doubted:model", "options:model=large"]
  // A session that left the agent answers the call, stops the agent and
  // ends the agent's part of the turn, keeping nothing it says after.
  call()
  let assert #(Ok(driver.Left), log) = play(scene, "leave", [])
  assert !list.any(log, string.contains(_, "still talking"))
  close(scene)
}

/// Calls python through the bridge once a turn serves the token.
fn served() -> String {
  let result =
    poll.until(5000, 5, fn() {
      case bridge.python("tok", "{\"code\":\"1\"}") {
        bridge.Answered(bridge.Served(text, _)) -> Ok(text)
        bridge.Failed(why) -> Ok("failed: " <> why)
        bridge.NoTurn -> Error(Nil)
      }
    })
  case result {
    Ok(text) -> text
    Error(Nil) -> "no turn"
  }
}

pub fn a_stopped_turn_cancels_the_agent_and_keeps_its_text_test() -> Nil {
  let scene = scene()
  let turn_process = process.self()
  process.spawn(fn() { turn.cancel_call(turn_process, turn.latch()) })
  let assert #(Error(loop.RunFailed("cancelled")), log) =
    play(scene, "wait", [])
  assert list.last(log) == Ok("Interrupted assistant:working|")
  close(scene)
}

pub fn a_turn_ends_as_failed_when_the_agent_stops_short_test() -> Nil {
  let scene = scene()
  let assert #(
    Error(loop.ModelStopped(types.LengthLimit, _)),
    ["started", "taken", "request:15/2"],
  ) = play(scene, "long", [])
  // A prompt the agent refused is not in its conversation, so the turn does
  // not say it was taken: the next one must send the session's history again.
  let assert #(Error(loop.RunFailed(refused)), ["started"]) =
    play(scene, "refuse", [])
  assert string.contains(refused, "out of quota")
  // agy reports a turn it could not run as an ordinary reply.
  let assert #(Error(loop.RunFailed(broken)), _) = play(scene, "broken", [])
  assert broken == "failed to construct executor: no such tool"
  let assert #(Error(loop.RunFailed(why)), log) = play(scene, "exit", [])
  assert string.contains(why, "exited")
  assert list.contains(log, "Interrupted assistant:bye|")
  runtime.stop(scene.host)
}
