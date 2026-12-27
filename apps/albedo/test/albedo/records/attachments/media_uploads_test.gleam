//// e2e would wait a day for retention, so the clock is passed in here.

import albedo/platform/refusal
import albedo/records/attachments/media_uploads
import albedo/support/scratch
import albedo_clock
import albedo_file
import gleam/bit_array
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/order
import gleam/result

const upload = "01a1effe-0cbb-7720-9e7c-9cb7387a1e42"

const later = "01a1effe-0d38-71d6-bc3f-d990b3a3543e"

fn wav() -> BitArray {
  samples_wav(4)
}

fn samples_wav(samples: Int) -> BitArray {
  let format = <<
    1:16-little, 1:16-little, 8000:32-little, 16_000:32-little, 2:16-little,
    16:16-little,
  >>
  let chunks = <<
    "fmt ":utf8,
    16:32-little,
    format:bits,
    "data":utf8,
    { 2 * samples }:32-little,
    0:size({ 16 * samples }),
  >>
  <<
    "RIFF":utf8,
    { 4 + bit_array.byte_size(chunks) }:32-little,
    "WAVE":utf8,
    chunks:bits,
  >>
}

pub fn an_upload_expires_after_its_retention_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let day = media_uploads.retention_seconds
  let assert Ok(saved) =
    media_uploads.save(
      home,
      "session",
      upload,
      "audio/wav",
      wav(),
      albedo_clock.system_seconds(),
    )
  let written = saved.written_seconds
  let assert Ok(_) =
    media_uploads.read(home, "session", upload, written + day - 1)
  let assert Error(refusal.UploadUnknown) =
    media_uploads.read(home, "session", upload, written + day)

  // expired uploads go before the bound is counted, so the next save clears this one.
  let assert Ok(_) =
    media_uploads.save(
      home,
      "session",
      later,
      "audio/wav",
      wav(),
      written + day,
    )
  let assert Ok(None) =
    albedo_file.read_optional(home <> "/uploads/session/" <> upload)
  scratch.cleanup(home)
}

pub fn two_uploads_racing_for_one_id_keep_one_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let ids = [
    "01a1effe-0e00-7000-8000-000000000001",
    "01a1effe-0e00-7000-8000-000000000002",
    "01a1effe-0e00-7000-8000-000000000003",
    "01a1effe-0e00-7000-8000-000000000004",
    "01a1effe-0e00-7000-8000-000000000005",
  ]
  list.each(ids, fn(id) {
    let answers = process.new_subject()
    list.each([100, 101], fn(samples) {
      process.spawn(fn() {
        process.send(
          answers,
          media_uploads.save(
            home,
            "session",
            id,
            "audio/wav",
            samples_wav(samples),
            albedo_clock.system_seconds(),
          ),
        )
      })
    })
    // Completion is bounded by EUnit. The contract here is which write won.
    let first = process.receive_forever(answers)
    let second = process.receive_forever(answers)
    let assert [Ok(_), Error(refusal.IdConflict)] =
      list.sort([first, second], fn(a, _) {
        case result.is_ok(a) {
          True -> order.Lt
          False -> order.Gt
        }
      })
  })
  scratch.cleanup(home)
}
