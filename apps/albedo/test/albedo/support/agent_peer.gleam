//// A Python program that plays an ACP agent for tests: it answers the
//// handshake, opens and resumes conversations it remembers in a directory,
//// takes config options, and answers prompts by their last line. A prompt
//// that starts with `python ` runs the rest through the MCP address its
//// conversation was given, as a real agent's tool call does. Several calls
//// split by ` ;; ` are one step after `together `, all announced and started
//// at once as `omp` does, or `in turn `, each announced and made once the one
//// before it was answered, or `listed `, which announces them all first.
//// After `steps ` each is a step of its own. It writes
//// every request it receives to `log.ndjson` in its directory, and each
//// tool result it read as a `test/result` entry. With `PEER_USED_STEP` it
//// reports each conversation as that many tokens fuller per prompt, in a
//// window of `PEER_WINDOW`; a file `used-step` in its directory names
//// another step. A prompt whose last block asks for a summary is answered
//// `SUMMARY-zq`, or refused while a file `fail-summary` is in its
//// directory, and refused once for a file `fail-summary-once`, which it
//// deletes. A prompt `hang` is not answered until its conversation is
//// cancelled: the peer then waits a moment, reports `LATE-zq` and answers
//// that it was cancelled. With `PEER_AUTH`, the ids of the ways to sign in
//// it advertises, it refuses to open or resume a conversation until a file
//// `signed-in` is in its directory, which `authenticate` writes. A file
//// `auth-hang` leaves `authenticate` unanswered, `auth-refuse` has it
//// refused, and `auth-useless` has it answered without signing anyone in.
//// It writes its process id to `pid`, so a test can see that it ended.
//// With `PEER_PLAIN` it reports no settings at all for a conversation.

import albedo/agent/acp_client/connection
import albedo_file
import albedo_ports/subprocess
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const source =
  "
import json, os, sys, threading, time, urllib.request
home = os.environ['PEER_DIR']
with open(os.path.join(home, 'pid'), 'w') as mine:
    mine.write(str(os.getpid()))
def send(message):
    sys.stdout.write(json.dumps(message) + '\\n')
    sys.stdout.flush()
def result(i, value):
    send({'jsonrpc': '2.0', 'id': i, 'result': value})
def refuse(i, message, code=-32603):
    send({'jsonrpc': '2.0', 'id': i, 'error': {'code': code, 'message': message}})
def there(name):
    return os.path.exists(os.path.join(home, name))
def signed_out():
    return bool(os.environ.get('PEER_AUTH')) and not there('signed-in')
def note(message):
    with open(os.path.join(home, 'log.ndjson'), 'a') as log:
        log.write(json.dumps(message) + '\\n')
def known():
    try:
        with open(os.path.join(home, 'known.json')) as kept:
            return json.load(kept)
    except OSError:
        return {}
def keep(conversations):
    with open(os.path.join(home, 'known.json'), 'w') as kept:
        json.dump(conversations, kept)
state = {'model': 'small', 'thought_level': 'low', 'mode': 'default'}
used = {}
hanging = {}
choices = {'model': ['small', 'large'], 'thought_level': ['low', 'high'], 'mode': ['default', 'plan']}
def options():
    if os.environ.get('PEER_PLAIN') == '1':
        return []
    return [{'id': k, 'name': k, 'currentValue': state[k], 'options': [{'value': v, 'name': v} for v in choices[k]]} for k in state]
def update(session, body):
    send({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': session, 'update': body}})
def chunk(session, text):
    update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': text}})
def python(url, code):
    body = json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call', 'params': {'name': 'python', 'arguments': {'code': code}}}).encode()
    request = urllib.request.Request(url, data=body, headers={'Content-Type': 'application/json'})
    with urllib.request.urlopen(request, timeout=120) as answer:
        return json.load(answer)['result']['content'][0]['text']
def cells(session, mode, codes):
    given = [{'ServerName': 'albedo', 'ToolName': 'python', 'Arguments': {'code': code}} for code in codes]
    def announce(n):
        update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 'm%d' % n, 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': given[n]})
    def run(n):
        note({'method': 'test/result', 'params': {'text': python(known()[session], codes[n])}})
    if mode == 'together':
        for n in range(len(codes)):
            announce(n)
        calls = [threading.Thread(target=run, args=(n,)) for n in range(len(codes))]
        for call in calls:
            call.start()
            time.sleep(0.02)
        for call in calls:
            call.join()
    else:
        if mode == 'listed':
            for n in range(len(codes)):
                announce(n)
        for n in range(len(codes)):
            if mode == 'steps' and n:
                time.sleep(1)
            if mode != 'listed':
                announce(n)
            run(n)
    chunk(session, 'read %d results' % len(codes))
for line in sys.stdin:
    m = json.loads(line)
    method, i, p = m.get('method'), m.get('id'), m.get('params') or {}
    if method:
        note(m)
    if method == 'initialize':
        takes = {'mcpCapabilities': {'http': os.environ.get('PEER_HTTP', '1') == '1'}, 'promptCapabilities': {'image': True}}
        if os.environ.get('PEER_RESUMES') == '1':
            takes['sessionCapabilities'] = {'resume': {}}
        if os.environ.get('PEER_CLOSES') == '1':
            takes.setdefault('sessionCapabilities', {})['close'] = {}
        if os.environ.get('PEER_APPENDS') == '1':
            takes['_meta'] = {'antigravity': {'systemPrompt': {'append': True}}}
        ways = [{'id': way, 'name': way} for way in os.environ.get('PEER_AUTH', '').split(',') if way]
        result(i, {'protocolVersion': 1, 'agentCapabilities': takes, 'agentInfo': {'name': 'peer', 'version': '0'}, 'authMethods': ways})
    elif method == 'authenticate':
        if there('auth-hang'):
            continue
        elif there('auth-refuse'):
            refuse(i, 'Sign-in was cancelled.', -32800)
        else:
            if not there('auth-useless'):
                open(os.path.join(home, 'signed-in'), 'w').close()
            result(i, {})
    elif method in ('session/new', 'session/resume') and signed_out():
        refuse(i, 'Authentication required', -32000)
    elif method == 'session/new':
        conversations = known()
        session = 'conv-%d' % (len(conversations) + 1)
        servers = p.get('mcpServers') or []
        conversations[session] = servers[0]['url'] if servers else ''
        keep(conversations)
        result(i, {'sessionId': session, 'configOptions': options()})
    elif method == 'session/resume':
        conversations = known()
        if p['sessionId'] in conversations:
            conversations[p['sessionId']] = p['mcpServers'][0]['url']
            keep(conversations)
            result(i, {'configOptions': options()})
        else:
            refuse(i, 'no such conversation')
    elif method == 'session/close':
        if p['sessionId'] in hanging:
            result(hanging.pop(p['sessionId']), {'stopReason': 'cancelled'})
        result(i, {})
    elif method == 'session/set_config_option':
        if p['value'] == 'refused':
            refuse(i, 'no such value')
        else:
            state[p['configId']] = p['value']
            result(i, {'configOptions': options()})
    elif method == 'session/cancel':
        if p['sessionId'] in hanging:
            time.sleep(0.3)
            chunk(p['sessionId'], 'LATE-zq')
            result(hanging.pop(p['sessionId']), {'stopReason': 'cancelled'})
    elif method == 'session/prompt':
        session = p['sessionId']
        said = [block.get('text', '') for block in p['prompt'] if block['type'] == 'text']
        last = said[-1] if said else ''
        done = {'stopReason': 'end_turn', 'usage': {'inputTokens': 10, 'outputTokens': 2, 'cachedReadTokens': 5, 'cachedWriteTokens': 0, 'thoughtTokens': 1}}
        if 'summary' in last.lower():
            once = os.path.join(home, 'fail-summary-once')
            if os.path.exists(once):
                os.remove(once)
                refuse(i, 'no summary this time')
            elif os.path.exists(os.path.join(home, 'fail-summary')):
                refuse(i, 'no summary today')
            else:
                chunk(session, 'SUMMARY-zq')
                result(i, done)
            continue
        step = int(os.environ.get('PEER_USED_STEP', '0'))
        try:
            with open(os.path.join(home, 'used-step')) as stepped:
                step = int(stepped.read())
        except OSError:
            pass
        if step:
            used[session] = used.get(session, 0) + step
            update(session, {'sessionUpdate': 'usage_update', 'used': used[session], 'size': int(os.environ.get('PEER_WINDOW', '1000000'))})
        if last.startswith('python '):
            code = last[len('python '):]
            given = {'ServerName': 'albedo', 'ToolName': 'python', 'Arguments': {'code': code}}
            update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 'c1', 'name': 'call_mcp_tool', 'status': 'in_progress', 'rawInput': given})
            read = python(known()[session], code)
            note({'method': 'test/result', 'params': {'text': read}})
            ran = json.JSONDecoder().raw_decode(read)[0]
            update(session, {'sessionUpdate': 'tool_call_update', 'toolCallId': 'c1', 'name': 'call_mcp_tool', 'status': 'completed', 'rawInput': given, 'rawOutput': 'x'})
            chunk(session, 'it printed ' + str(ran.get('output', '')).strip())
        elif ' ;; ' in last:
            mode = next(mode for mode in ('together', 'in turn', 'listed', 'steps') if last.startswith(mode + ' '))
            cells(session, mode, last[len(mode) + 1:].split(' ;; '))
        elif last == 'hang':
            hanging[session] = i
            continue
        elif last == 'exit':
            sys.exit(2)
        else:
            chunk(session, 'heard ' + last)
        result(i, done)
"

/// Writes the program into `directory` and returns its path.
pub fn install(directory: String) -> String {
  let path = directory <> "/peer.py"
  let assert Ok(Nil) = albedo_file.write(path, bit_array.from_string(source))
  path
}

/// A launch of the program installed in `directory`, which is also where it
/// keeps its conversations and its log. `flags` are `PEER_RESUMES`,
/// `PEER_CLOSES` and `PEER_APPENDS`, each `"1"` to advertise the
/// capability.
pub fn launch(
  directory: String,
  flags: List(#(String, String)),
) -> connection.Launch {
  let assert Ok(python) = subprocess.on_path("python3")
  connection.Launch(
    python,
    [install(directory)],
    [#("PEER_DIR", directory), ..flags],
    directory,
  )
}

pub fn command(directory: String) -> List(String) {
  let assert connection.Launch(program, arguments, _, _) = launch(directory, [])
  [program, ..arguments]
}

/// Every request and notification the program received, oldest first, as
/// its method and params.
pub fn heard(directory: String) -> List(#(String, Dynamic)) {
  case albedo_file.read(directory <> "/log.ndjson") {
    Error(Nil) -> []
    Ok(bytes) -> {
      let assert Ok(text) = bit_array.to_string(bytes)
      string.split(text, "\n")
      |> list.filter(fn(line) { line != "" })
      |> list.map(fn(line) {
        let assert Ok(message) =
          json.parse(line, {
            use method <- decode.field("method", decode.string)
            use params <- decode.optional_field(
              "params",
              dynamic.nil(),
              decode.dynamic,
            )
            decode.success(#(method, params))
          })
        message
      })
    }
  }
}

/// Whether the program last started in `directory` still runs.
pub fn running(directory: String) -> Bool {
  case albedo_file.read(directory <> "/pid") {
    Error(Nil) -> False
    Ok(bytes) -> {
      let assert Ok(pid) = bit_array.to_string(bytes)
      let probe = "kill -0 " <> pid <> " 2>/dev/null"
      subprocess.execute("/bin/sh", ["-c", probe], None, Some(5000)).0 == 0
    }
  }
}

/// The methods of `heard`, in order.
pub fn methods(directory: String) -> List(String) {
  list.map(heard(directory), fn(message) { message.0 })
}
