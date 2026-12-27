//// Offline: writes the persisted-term fixtures under
//// test/fixtures/persisted-terms, one directory per family. Run it from the
//// repository root on the build whose formats the fixtures pin:
//// gleam run -m albedo/manual/record_persisted_terms
////
//// Current forms come from the production encoders. Legacy forms, which no
//// encoder writes any more, are built as the decoders document them. Then
//// `python3 test/harness/daemon/persisted_terms_test.py --record` writes what each
//// fixture decodes to. Record both on a build from before any module rename
//// (robot-docs/migrations.md, "Persisted terms"); the fixtures are not
//// re-recorded after a rename, which is what lets them catch one.

import albedo/kernel as python
import albedo/kernel/cell_codec
import albedo/kernel/protocol/cell_status
import albedo/records/storage/operations
import albedo/records/storage/submission
import albedo_bytes/term_codec
import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/catalog/skills
import albedo_ext_memory/files as memory_files
import albedo_file
import albedo_model as types
import albedo_sdk/image_codec
import albedo_sdk/letter
import albedo_sdk/skills/catalog as skills_catalog
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const root = "test/fixtures/persisted-terms"

/// A 1x1 PNG.
const png =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="

const hash = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

/// The revision the models-index fixtures name: the test gives its catalog
/// file this size and modification time.
pub const models_catalog_size = 9

pub const models_catalog_modified = 1_700_000_000

pub fn main() -> Nil {
  submissions()
  displays()
  transcripts()
  cells()
  extension_caches()
  io.println("persisted-term fixtures written to " <> root)
}

fn submissions() -> Nil {
  let inline = inline_image()
  let file = operations.FileMetadata("notes.txt", 12)
  let current =
    submission.Submission(
      display: "look",
      text: "look at this",
      client_id: "client-1",
      source: submission.Chat,
      images: [inline, inline],
      submission_id: Some("submission-1"),
      operation_id: Some("operation-1"),
      title_text: Some("look"),
      files: [file],
      skill: None,
    )
  write("submission", "chat-images", submission.encode(current))
  write(
    "submission",
    "mail-answer-skill",
    submission.encode(
      submission.Submission(
        ..current,
        source: submission.Mail("mail-1", letter.Answer(True)),
        images: [],
        skill: Some(skills_catalog.Load(
          "review",
          skills_catalog.Workspace,
          "/workspace/.agents/skills/review/SKILL.md",
        )),
      ),
    ),
  )
  write(
    "submission",
    "mail-stopped",
    submission.encode(
      submission.Submission(
        ..current,
        source: submission.Mail(
          "mail-2",
          letter.Stopped("child", letter.CredentialRefused),
        ),
        images: [],
        skill: Some(skills_catalog.Load("plan", skills_catalog.BuiltIn, "")),
      ),
    ),
  )
  write(
    "submission",
    "mail-input",
    submission.encode(
      submission.Submission(
        ..current,
        source: submission.Mail("mail-3", letter.Input(letter.Editor)),
        skill: Some(skills_catalog.Load("mine", skills_catalog.User, "/u")),
      ),
    ),
  )
  list.each(
    [
      #("note", submission.Note("work")),
      #("shell", submission.Shell("shell-1")),
      #("job-wake", submission.JobWake),
      #("continue", submission.Continue),
      #("acp", submission.Acp),
    ],
    fn(source) {
      write(
        "submission",
        source.0,
        submission.encode(
          submission.Submission(..current, source: source.1, images: []),
        ),
      )
    },
  )
  // Submissions saved before attached files, title text, or a skill load:
  // the record without its last one, two, or three fields.
  let fields = [
    to_dynamic(atom.create("submission")),
    to_dynamic("legacy"),
    to_dynamic("legacy text"),
    to_dynamic("client-2"),
    to_dynamic(submission.Chat),
    to_dynamic([inline]),
    to_dynamic(Some("submission-2")),
    to_dynamic(None),
  ]
  write("submission", "legacy-8", encode_tuple(fields))
  write(
    "submission",
    "legacy-9",
    encode_tuple(list.append(fields, [to_dynamic(Some("legacy"))])),
  )
  write(
    "submission",
    "legacy-10",
    encode_tuple(list.append(fields, [to_dynamic(None), to_dynamic([file])])),
  )
}

/// A saved display is `{display, Text, Source, ClientId, OperationId, Images,
/// TitleText, Files}`. Earlier daemons saved one image as an option and
/// stopped after the images or the title.
fn displays() -> Nil {
  let image = operations.ImageMetadata("image/png", 1, 1, 68)
  let file = operations.FileMetadata("notes.txt", 12)
  let head = [
    to_dynamic(atom.create("display")),
    to_dynamic("shown"),
    to_dynamic("chat"),
    to_dynamic("client-1"),
    to_dynamic(Some("operation-1")),
  ]
  write(
    "display",
    "current",
    encode_tuple(
      list.append(head, [
        to_dynamic([image, image]),
        to_dynamic(Some("title")),
        to_dynamic([file]),
      ]),
    ),
  )
  write(
    "display",
    "note-source",
    encode_tuple([
      to_dynamic(atom.create("display")),
      to_dynamic("noted"),
      to_dynamic("work"),
      to_dynamic("client-2"),
      to_dynamic(None),
      to_dynamic([]),
      to_dynamic(None),
      to_dynamic([]),
    ]),
  )
  write(
    "display",
    "title-7",
    encode_tuple(
      list.append(head, [to_dynamic([image]), to_dynamic(Some("title"))]),
    ),
  )
  write("display", "list-6", encode_tuple(list.append(head, [to_dynamic([])])))
  write(
    "display",
    "option-some-6",
    encode_tuple(list.append(head, [to_dynamic(Some(image))])),
  )
  write(
    "display",
    "option-none-6",
    encode_tuple(list.append(head, [to_dynamic(None)])),
  )
}

fn transcripts() -> Nil {
  let inline = inline_image()
  let stored = stored_image()
  let pack = fn(name, input) {
    write("transcript", name, transcript_codec.pack(input))
  }
  pack("user", types.User("hello"))
  pack("assistant", types.Assistant("hi"))
  pack("user-image-inline", types.UserImage("see", [inline]))
  pack("user-image-stored", types.UserImage("see", [stored, inline]))
  pack("tool-output-images", types.ToolOutput("call-1", "done", [stored]))
  pack("tool-output-plain", types.ToolOutput("call-2", "done", []))
  pack(
    "tool-output-clip-fps",
    types.ToolOutput("call-4", "shown", [sampled_clip(), stored]),
  )
  pack(
    "replay-responses",
    types.Replay(types.replay_item(
      types.Responses,
      json_value(
        "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"x\"}",
      ),
    )),
  )
  pack(
    "replay-chat",
    types.Replay(types.replay_item(
      types.ChatCompletions,
      json_value(
        "{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"python\",\"arguments\":\"{}\"}}]}",
      ),
    )),
  )
  let fit = transcript_codec.pack_fit("fitted", hash, stored)
  write("transcript", "image-fit-as-row", fit)
  write("transcript-fit", "image-fit", fit)
  // Rows from before several images held one image, not a list, and tool
  // outputs from before tool images held no image list.
  let packed_image = image_codec.pack(inline)
  write(
    "transcript",
    "legacy-user-image-single",
    term_codec.encode(#(
      1,
      dynamic.array([
        to_dynamic(atom.create("user_image")),
        to_dynamic("one"),
        packed_image,
      ]),
    )),
  )
  write(
    "transcript",
    "legacy-tool-output",
    term_codec.encode(#(
      1,
      dynamic.array([
        to_dynamic(atom.create("tool_output")),
        to_dynamic("call-3"),
        to_dynamic("old"),
      ]),
    )),
  )
  write(
    "transcript-list",
    "inputs",
    transcript_codec.pack_list([
      types.User("hello"),
      types.UserImage("see", [stored]),
      types.Assistant("hi"),
    ]),
  )
}

fn cells() -> Nil {
  let outcome =
    python.Outcome(
      id: "cell-1",
      status: cell_status.Succeeded,
      output: "out",
      value: "1",
      truncated: False,
      images: [inline_image(), stored_image()],
      image_errors: ["too large"],
      duration: Some(1.5),
    )
  write("cell", "succeeded", cell_codec.pack(Ok(outcome)))
  write(
    "cell",
    "succeeded-clip-fps",
    cell_codec.pack(Ok(python.Outcome(..outcome, images: [sampled_clip()]))),
  )
  write(
    "cell",
    "failed",
    cell_codec.pack(Ok(
      python.Outcome(
        ..outcome,
        status: cell_status.Failed,
        images: [],
        image_errors: [],
        duration: None,
      ),
    )),
  )
  write(
    "cell",
    "interrupted",
    cell_codec.pack(Ok(
      python.Outcome(..outcome, status: cell_status.Interrupted),
    )),
  )
  list.each(
    [
      #("error-busy", python.Busy),
      #("error-lost", python.Lost),
      #("error-invalid", python.Invalid("bad code")),
      #("error-unavailable", python.Unavailable("no kernel")),
    ],
    fn(error) { write("cell", error.0, cell_codec.pack(Error(error.1))) },
  )
  // Cells journaled before timing carry no duration, and those journaled
  // before images carry neither image field.
  let head = [
    to_dynamic(atom.create("outcome")),
    to_dynamic("cell-2"),
    to_dynamic(cell_status.Succeeded),
    to_dynamic("out"),
    to_dynamic("2"),
    to_dynamic(True),
  ]
  let ok = fn(fields) { term_codec.encode(#(1, Ok(dynamic.array(fields)))) }
  write(
    "cell",
    "legacy-8",
    ok(
      list.append(head, [
        to_dynamic([image_codec.pack(inline_image())]),
        to_dynamic([]),
      ]),
    ),
  )
  write("cell", "legacy-6", ok(head))
  write(
    "cell-trace",
    "trace",
    cell_codec.pack_trace(json_value(
      "{\"activities\":[{\"kind\":\"read\",\"path\":\"a.txt\"}],\"changes\":[]}",
    )),
  )
}

fn extension_caches() -> Nil {
  write(
    "mcp",
    "v2",
    catalogue.encode(#(
      [
        catalogue.Operation(
          advertised: "fs_read",
          server: "fs",
          kind: catalogue.Tool,
          raw: "read",
          timeout: 30_000,
          description: "Read a file",
          schema: json_value("{\"type\":\"object\"}"),
          headers: [#(["auth"], "token")],
          title: None,
          annotations: catalogue.no_annotations,
          output_schema: None,
        ),
        catalogue.Operation(
          advertised: "fs_docs",
          server: "fs",
          kind: catalogue.Resource,
          raw: "docs://index",
          timeout: 30_000,
          description: "",
          schema: json_value("{}"),
          headers: [],
          title: None,
          annotations: catalogue.no_annotations,
          output_schema: None,
        ),
        catalogue.Operation(
          advertised: "fs_prompt",
          server: "fs",
          kind: catalogue.Prompt,
          raw: "summarise",
          timeout: 30_000,
          description: "Summarise",
          schema: json_value("{}"),
          headers: [],
          title: None,
          annotations: catalogue.no_annotations,
          output_schema: None,
        ),
      ],
      catalogue.Summary(
        description: "Files",
        resources: [catalogue.SummaryItem("docs://index", "Index")],
        resource_templates: [catalogue.SummaryItem("docs://{name}", "")],
        prompts: [],
        skills: [],
      ),
    )),
  )
  // A tool saved with its title, annotations and output schema.
  write(
    "mcp",
    "v2-metadata",
    catalogue.encode(#(
      [
        catalogue.Operation(
          advertised: "weather_get",
          server: "weather",
          kind: catalogue.Tool,
          raw: "get",
          timeout: 30_000,
          description: "Get the weather",
          schema: json_value("{\"type\":\"object\"}"),
          headers: [],
          title: Some("Weather"),
          annotations: catalogue.Annotations(
            title: Some("Get weather"),
            read_only: Some(True),
            destructive: Some(False),
            idempotent: Some(True),
            open_world: Some(True),
          ),
          output_schema: Some(json_value(
            "{\"type\":\"object\",\"properties\":{\"celsius\":{\"type\":\"number\"}}}",
          )),
        ),
      ],
      catalogue.Summary(
        description: "",
        resources: [],
        resource_templates: [],
        prompts: [],
        skills: [],
      ),
    )),
  )
  // A server that serves Agent Skills (SEP-2640).
  write(
    "mcp",
    "v2-skills",
    catalogue.encode(#(
      [],
      catalogue.Summary(
        description: "",
        resources: [],
        resource_templates: [],
        prompts: [],
        skills: [
          skills.Listed(
            uri: "skill://docs/atproto/SKILL.md",
            name: "atproto",
            description: "Answer questions about atproto",
          ),
        ],
      ),
    )),
  )
  let sources = [#(<<"key-1">>, <<"digest-1">>)]
  write(
    "memory",
    "done",
    memory_files.encode_receipt(memory_files.Done(sources)),
  )
  write(
    "memory",
    "pending",
    memory_files.encode_receipt(
      memory_files.Pending(sources, <<"before">>, <<"after">>),
    ),
  )
  // The models index beside a catalog of the revision above: version 4,
  // `{4, {Size, Modified}, Index, Providers}`, and version 3, which kept the
  // index and providers in a map.
  let model = #(
    "gpt-5",
    to_dynamic(400_000),
    to_dynamic(atom.create("null")),
    ["text", "image"],
    ["low", "high"],
    "GPT-5",
  )
  let index = dict.from_list([#("gpt-5", [#("openai", model)])])
  let providers =
    dict.from_list([
      #(
        "openai",
        #(
          "api.openai.com",
          to_dynamic(atom.create("null")),
          ["OPENAI_API_KEY"],
          ["gpt-5"],
        ),
      ),
    ])
  let revision = #(models_catalog_size, models_catalog_modified)
  write(
    "models-index",
    "v4",
    term_codec.encode_compressed(#(4, revision, index, providers), 1),
  )
  write(
    "models-index",
    "v3",
    term_codec.encode_compressed(
      #(
        3,
        revision,
        dict.from_list([
          #(atom.create("index"), to_dynamic(index)),
          #(atom.create("providers"), to_dynamic(providers)),
        ]),
      ),
      1,
    ),
  )
}

fn inline_image() -> types.Image {
  let assert Ok(bytes) = bit_array.base64_decode(png)
  let assert Ok(image) =
    types.image("image/png", png, 1, 1, bit_array.byte_size(bytes))
  image
}

fn stored_image() -> types.Image {
  let bytes = 68
  let assert Ok(image) =
    types.stored_image(
      "image/png",
      hash,
      4 * { { bytes + 2 } / 3 },
      fn() { Error(Nil) },
      1,
      1,
      bytes,
    )
  image
}

fn sampled_clip() -> types.Image {
  let bytes = 20
  let assert Ok(image) =
    types.stored_image(
      "video/webm",
      hash,
      4 * { { bytes + 2 } / 3 },
      fn() { Error(Nil) },
      0,
      0,
      bytes,
    )
  let assert Ok(image) = types.with_fps(image, Some(5.0))
  image
}

fn json_value(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

fn write(family: String, name: String, bytes: BitArray) -> Nil {
  let directory = root <> "/" <> family
  let _ = ensure_path(directory <> "/")
  let path = directory <> "/" <> name <> ".etf"
  case albedo_file.write_private(path, bytes) {
    Ok(Nil) -> Nil
    Error(reason) ->
      panic as { "could not write " <> path <> ": " <> string.inspect(reason) }
  }
}

fn encode_tuple(fields: List(Dynamic)) -> BitArray {
  term_codec.encode(dynamic.array(fields))
}

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "filelib", "ensure_path")
fn ensure_path(path: String) -> Dynamic
