//// Third-party image drivers cannot be installed through the production
//// daemon API. A synthetic registry must exercise the real Python tool,
//// admission, reference resolution and publication without loading Codex.

import albedo/kernel/protocol/cell_status
import albedo/runtime
import albedo/session/session_fixture
import albedo/support/scratch
import albedo_ext_imagegen/extension as imagegen_extension
import albedo_sdk/extension
import albedo_sdk/imagegen
import gleam/erlang/process
import gleam/io
import gleam/option.{None, Some}
import gleeunit/should

const png =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"

fn driver(
  name: String,
  called: process.Subject(#(String, imagegen.Request)),
  output: Result(imagegen.Output, String),
) -> extension.Extension {
  extension.Extension(
    name,
    "Synthetic image driver",
    [],
    [
      extension.ImagegenPlugin(
        imagegen.Provider(name, "Test " <> name, fn(request) {
          process.send(called, #(name, request))
          output
        }),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn fixture(
  drivers: List(extension.Extension),
) -> #(runtime.Runtime, runtime.Session, String) {
  let workspace = scratch.directory("runtime-workspace-")
  let assert Ok(host) =
    runtime.start_with_extensions(":memory:", [
      imagegen_extension.extension(),
      ..drivers
    ])
  session_fixture.initialise(host)
  session_fixture.create(host, "image-driver-test", workspace)
  let assert Ok(session) =
    runtime.open_session(host, "image-driver-test", workspace)
  #(host, session, workspace)
}

fn cell(host: runtime.Runtime, session: runtime.Session, code: String) -> Nil {
  let assert Ok(execution) = runtime.execute(host, session, code, 10_000)
  let assert Ok(outcome) = execution.result
  case outcome.status {
    cell_status.Succeeded -> Nil
    _ -> io.println(outcome.output)
  }
  outcome.status |> should.equal(cell_status.Succeeded)
}

fn close(host: runtime.Runtime, workspace: String) -> Nil {
  runtime.stop(host)
  scratch.cleanup(workspace)
}

pub fn another_driver_reuses_reference_resolution_metadata_and_publication_test() -> Nil {
  let called = process.new_subject()
  let output =
    imagegen.Output(png, "image/png", Some("req-test"), Some("gen-test"))
  let #(host, session, workspace) =
    fixture([driver("offline", called, Ok(output))])
  cell(
    host,
    session,
    "refs = await imagegen.providers()
assert refs == [{'name': 'offline', 'label': 'Test offline'}]
reference = Path('reference.png')
reference.write_bytes(base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC'))
result = await imagegen.generate('synthetic edit', references=[reference], transparent_background=True)
assert Path(result.path).read_bytes() == reference.read_bytes()
assert (result.width, result.height, result.mime_type) == (1, 1, 'image/png')
assert (result.request_id, result.generation_id) == ('req-test', 'gen-test')
show_image(result.path)",
  )
  let assert Ok(#("offline", request)) = process.receive(called, 100)
  request.prompt |> should.equal("synthetic edit")
  request.references |> should.equal([imagegen.Image("image/png", png)])
  request.transparent |> should.be_true
  request.session |> should.equal("image-driver-test")
  request.profile |> should.equal("provider")
  should.not_equal(request.call_id, "")
  process.receive(called, 0) |> should.equal(Error(Nil))
  close(host, workspace)
}

pub fn ambiguous_or_unknown_drivers_never_generate_and_failures_never_fallback_test() -> Nil {
  let called = process.new_subject()
  let #(host, session, workspace) =
    fixture([
      driver("first", called, Error("deliberate provider refusal")),
      driver(
        "second",
        called,
        Ok(imagegen.Output(png, "image/png", None, None)),
      ),
    ])
  cell(
    host,
    session,
    "for kwargs in [{}, {'provider': 'unknown'}]:
    try:
        await imagegen.generate('must not dispatch', **kwargs)
    except ImagegenError:
        pass
    else:
        raise AssertionError('missing provider selection was accepted')
assert not list(Path('output/imagegen').glob('*.png'))",
  )
  process.receive(called, 0) |> should.equal(Error(Nil))
  cell(
    host,
    session,
    "try:
    await imagegen.generate('one attempt', provider='first')
except ImagegenError as error:
    assert 'deliberate provider refusal' in str(error)
else:
    raise AssertionError('failure fell back to second provider')",
  )
  let assert Ok(#("first", _)) = process.receive(called, 100)
  process.receive(called, 0) |> should.equal(Error(Nil))
  cell(
    host,
    session,
    "await imagegen.generate('selected second', provider='second')",
  )
  let assert Ok(#("second", _)) = process.receive(called, 100)
  process.receive(called, 0) |> should.equal(Error(Nil))
  close(host, workspace)
}
