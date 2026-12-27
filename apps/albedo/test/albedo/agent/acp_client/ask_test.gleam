//// One question put to an agent outside a turn, against a Python peer that
//// plays the agent: the answer is the text the agent wrote in that
//// conversation, what it asks meanwhile is refused, and a refusal, a stop
//// and an agent that dies each end the question as what they are.

import albedo/agent/acp_client/ask
import albedo/agent/acp_client/connection
import albedo/agent/acp_client/wire
import albedo/records/turn
import albedo_ports/subprocess
import gleam/erlang/process
import gleam/option.{Some}
import gleam/string

const peer =
  "
import json, sys
def send(message):
    sys.stdout.write(json.dumps(message) + '\\n')
    sys.stdout.flush()
def chunk(session, text):
    send({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': session, 'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': text}}}})
def done(i, reason='end_turn'):
    send({'jsonrpc': '2.0', 'id': i, 'result': {'stopReason': reason, 'usage': {'inputTokens': 10, 'outputTokens': 2, 'cachedReadTokens': 5, 'cachedWriteTokens': 0, 'thoughtTokens': 1}}})
def read():
    return json.loads(sys.stdin.readline())
while True:
    line = sys.stdin.readline()
    if not line:
        break
    m = json.loads(line)
    if m.get('method') != 'session/prompt':
        continue
    i, session, text = m['id'], m['params']['sessionId'], m['params']['prompt'][0]['text']
    if text == 'answer':
        chunk(session, 'one')
        chunk('another', ' not this')
        send({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': session, 'update': {'sessionUpdate': 'agent_thought_chunk', 'content': {'type': 'text', 'text': ' nor this'}}}})
        send({'jsonrpc': '2.0', 'id': 'p1', 'method': 'session/request_permission', 'params': {'sessionId': session, 'toolCall': {'toolCallId': 'c1'}, 'options': [{'optionId': 'once', 'kind': 'allow_once'}]}})
        chunk(session, ' ' + read()['result']['outcome']['outcome'])
        send({'jsonrpc': '2.0', 'id': 'r1', 'method': 'fs/read_text_file', 'params': {}})
        chunk(session, ' ' + str(read()['error']['code']))
        done(i)
    elif text == 'refuse':
        send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32000, 'message': 'out of quota'}})
    elif text.startswith('long'):
        parts = [m]
        while not parts[-1]['params']['prompt'][-1]['text'].endswith('END'):
            later = read()
            send({'jsonrpc': '2.0', 'id': parts[-1]['id'], 'result': {'stopReason': 'end_turn'}})
            parts.append(later)
        chunk(session, '%d prompts: %s' % (len(parts), ''.join(p['params']['prompt'][0]['text'] for p in parts).replace('\\n', '/')))
        done(parts[-1]['id'])
    elif text == 'wait':
        chunk(session, 'working')
        read()
        done(i, 'cancelled')
    elif text == 'exit':
        sys.exit(2)
"

pub fn a_question_is_answered_by_what_the_agent_wrote_test() -> Nil {
  let assert Ok(python) = subprocess.on_path("python3")
  let assert Ok(agent) =
    connection.start(
      connection.Launch(python, ["-c", peer], [], "/"),
      process.self(),
      process.new_subject(),
    )
  let said = fn(text) { ask.ask(agent, "conv", [wire.Text(text)], Some(12)) }
  // Text of another conversation and thinking are not the answer. A
  // permission request is answered as cancelled, and any other is refused.
  assert said("answer")
    == Ok(ask.Answer(
      "one cancelled -32601",
      wire.EndTurn,
      Some(wire.Usage(10, 2, 5, 0, 1)),
    ))
  assert said("refuse")
    == Error(ask.Refused("the agent refused the prompt: out of quota"))
  // More text than the agent takes in one prompt goes as several, in order,
  // and the last one's answer is the answer.
  assert said("long\nquestion\nto the END")
    == Ok(ask.Answer(
      "3 prompts: long/question/to the END",
      wire.EndTurn,
      Some(wire.Usage(10, 2, 5, 0, 1)),
    ))
  // A stopped worker tells the agent and waits no longer.
  let asker = process.self()
  process.spawn(fn() { turn.cancel_call(asker, turn.latch()) })
  assert said("wait") == Error(ask.Stopped)
  let assert Error(ask.Failed(why)) = said("exit")
  assert string.contains(why, "exited")
}
