# Audio and video input

A model can read audio and video clips beside text and images. A clip travels as
a [`types.Image`](../packages/albedo_model/src/albedo_model.gleam) whose MIME
type is one of `types.clip_types`, and `types.media_kind` tells a picture from
an audio or video clip. A clip has no dimensions, so its width and height are 0.
Everything that carries images also carries clips, including user uploads, tool
results, the transcript, the image store, and history reads.

## Formats and limits

[`albedo_image/clip`](../packages/albedo_image/src/albedo_image/clip.gleam)
reads the MIME type from the clip's container and refuses a clip cut short where
the container can tell:

| Type         | Container                        | Checked                                                       |
| ------------ | -------------------------------- | ------------------------------------------------------------- |
| `audio/wav`  | RIFF `WAVE`                      | RIFF size covers the file, with `fmt ` and non-empty `data`.  |
| `audio/mpeg` | MP3 frames, optional ID3v2       | The first frame header is MPEG layer III.                     |
| `audio/aac`  | ADTS frames, optional ID3v2      | The frames run exactly to the end.                            |
| `audio/flac` | `fLaC`                           | STREAMINFO first, then metadata blocks and a frame.           |
| `audio/ogg`  | Ogg pages                        | The pages run to the end, and the first opens an audio codec. |
| `audio/mp4`  | ISO BMFF, brand `M4A ` or `M4B ` | Top-level boxes cover the file, one of them `moov`.           |
| `video/mp4`  | ISO BMFF, any other brand        | As `audio/mp4`. QuickTime (`qt  `) is refused.                |
| `video/webm` | EBML with DocType `webm`         | The segment runs to the end, or its size is unknown.          |

Matroska other than WebM, QuickTime, and Ogg video are refused. Nothing decodes
the audio or the pictures, so a clip that passes may still fail to play.

`albedo_image.inspect_media` reads pictures and clips, while
`albedo_image.inspect` reads pictures only. Use
[`image.media_from_base64`](../packages/albedo_sdk/src/albedo_sdk/image.gleam)
where a clip may arrive, as the proxy's `input_audio` parts do (WAV or MP3,
checked against the `format` they name). Use `image.from_base64` where only a
picture may arrive, as image generation references and the proxy's `image_url`
parts do. A stored clip read again is matched by `albedo_image.matches` against
its first bytes only.

### Size and cell limits

A clip holds at most `types.max_clip_bytes` (20 MiB) decoded, and a picture
holds at most `types.max_image_bytes` (5 MiB). `types.max_bytes(mime)` picks the
bound, and validation, uploads, and stored rows all read it. That ceiling is
Albedo's own limit for kernel memory, base64 in JSON, and resends.

A wire may declare a lower cap in `types.ImageLimits.max_clip_bytes` where its
provider has one, as the OpenAI wire does for Azure's 20 MB audio files. Because
the raw upload route cannot know the model, it keeps Albedo's ceiling, while the
wire's cap applies whenever a message names the clip or a cell attaches it:

- `types.media_refusal` refuses an oversized clip, the daemon sends the cap in
  each `execute` message as `max_clip_bytes`, and `show_media` raises past it.
- A request omits a clip in its history past the cap (after swapping in its
  copy) with `[N clip(s) omitted: this model takes clips of at most X MiB]`.

A cell attaches at most 4 pictures and clips together. Its pictures hold at most
5 MiB combined, keeping the result inside the kernel link's 8 MiB frame. Each
clip may hold 20 MiB and a cell's clips 40 MiB combined, because clips cross the
link in raw parts beside the result (see [Kernel](kernel.md#session-layer)). The
kernel's [`clip_type`](../python/runtime/cells/albedo_capture.py) ports the
Gleam reader so the cell fails at the call.
[`clip_header_parity_test`](../apps/albedo/test/albedo/assembly/composition/resources/clip_header_parity_test.gleam)
checks that both return the same answer over fixtures cut from real encoder
output, so change both readers together.

### Duration and placeholder pricing

Size estimates price a clip by how long it plays at the rates given by the
model's [media facts](#copies-a-model-takes-in) in `types.Fidelity.tokens`. The
shipped Gemini entries bill 32 tokens per second of audio and 66 per video frame
(258 before Gemini 3), at the clip's frame rate or the copy's, along with its
sound. `clip.duration_ms` reads duration from a WAV's byte rate and data size,
FLAC's STREAMINFO, an MP4's `mvhd`, an MP3's Xing or Info frame count or its
first frame's bitrate, and an AAC stream's ADTS frames. Ogg and WebM keep their
duration where only a full parse finds it.

[`runtime/clip_cost`](../apps/albedo/src/albedo/runtime/request/clip_cost.gleam)
reads a clip's payload once per daemon to learn its duration and passes the
pricer to the loop's `size.Route`, so an estimate does not change when a copy is
made. A clip with no duration, or for a model with no token rates, counts one
token per 400 decoded bytes in
[`size.gleam`](../packages/albedo_model/src/albedo_model/size.gleam). Provider
usage corrects the estimate ([compaction](compaction.md#request-preparation)),
and the context summary reports the same prices by kind as `media_tokens`
([context inspector](context.md#request-composition)).

Text that stands in for summarized media names each picture or clip with
`compaction.media_notes`, such as
`[clip audio/wav, 48044 bytes; binary omitted]`. That placeholder appears in a
summarizer's input, in `rolling`'s recap of summarized user messages, and in the
source that `coding-lcm` and `persistent-agent` keep verbatim when their
summarizer returns nothing.

## Which models read clips

`types.ImageLimits.media` names the clip types a session's provider reads. Each
upstream declares what its wire carries:

- Gemini `inlineData` takes every type (`types.gemini_clips`), covering Vertex
  and OpenCode Go's Gemini route.
- Chat Completions `input_audio` takes WAV and MP3 (`types.chat_audio`),
  covering the OpenAI-compatible extension on that protocol and OpenCode Go's
  Chat route.
- Responses `input_audio` takes WAV, MP3, Ogg and MP4 audio as an `audio_url`
  data url (`types.responses_audio`), covering the Codex extension. Its ChatGPT
  backend refuses FLAC and AAC, and refuses any audio to a model its catalog
  lists without audio input.
- Every other wire, including the OpenAI-compatible extension's Responses route
  and Anthropic Messages, takes none.

[`runtime.upstream`](../apps/albedo/src/albedo/runtime.gleam) keeps only the
types whose kind (`audio` or `video`) the model's catalog lists in
`input_modalities`. Unlike images, a model that no catalog describes reads no
clips unless this daemon saw a catalog answer for its endpoint and model in the
last week. That remembered answer prevents a model dropping out of a catalog
from turning clips in its sessions into notes and back, and the memory ends with
the daemon.

### The request gate

`types.readable_input` turns every clip a provider does not read into a note in
its message, such as `[1 clip(s) omitted: this model does not read audio/wav]`.
It also substitutes a note for a text-only model's pictures. The
[model loop](../apps/albedo/src/albedo/agent/model_loop/loop.gleam) applies it
when building a request, and `runtime.upstream` wraps every upstream's `stream`
and `count` with it. That wrapper prevents any request from reaching a wire with
a clip it would refuse, regardless of caller. The transcript keeps the clip, so
a session that switches back to a model that reads it sends it again.

A new clip is refused where it arrives:

- `show_media` raises in the cell, naming the types the model reads. The daemon
  checks a cell's clips again with `types.media_refusal` and reports any dropped
  clips in `image_errors`.
- A message's clip is refused with 409 `image_rejected` by the session's
  `refused_media` check, whether it came inline or as an upload, and whether the
  message is new or an edit of one still waiting.

Gemini nests only pictures in a function response. The
[Gemini](../packages/albedo_gemini/src/albedo_gemini/request.gleam) encoder
sends a tool result's clips in the following user turn, labelled
`Tool result media:`.

### Picture fitting

Pictures may be up to 16,384 px on either edge, 40 million pixels in area, and 5
MiB before base64 encoding. Admission and the kernel enforce those bounds
regardless of the model.
[`runtime/request/media_copies`](../apps/albedo/src/albedo/runtime/request/media_copies.gleam)
fits a picture wider or taller than the model's `max_edge` before the request
reaches the provider. A fitted picture may use more bytes than the original, but
never more than 5 MiB. If it cannot be fitted, the message carries an omission
note instead of sending a picture the provider would refuse.

For a stored picture, the fit is cached per payload and edge. The transcript and
`files.image()` keep the original, and a model with a looser edge limit can
receive it. A picture with no stored original, such as a temporary proxy input,
is fitted without saving a copy. Legacy `image_fit` rows still apply to the
earlier images they reference when history is loaded. New fits do not alter the
transcript.

### The clip budget

A request carries at most `types.ImageLimits.clip_budget` of clips as base64.
Each wire declares its budget beside `max_edge`, leaving the rest of its
provider's request limit (which counts the whole body) to text and pictures.
[`runtime.upstream`](../apps/albedo/src/albedo/runtime.gleam) caps the budget at
`types.request_clip_budget` (64 MiB), which is Albedo's own ceiling because
every turn resends the whole history's clips even when a provider accepts far
more. Every reader below takes the budget from the session's limits, and a wire
that carries no clips leaves both bounds at Albedo's ceilings.

| Wire                               | Budget              | Source                                                                                                                                                                                             |
| ---------------------------------- | ------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Vertex                             | 400 MiB, held to 64 | [500 MiB a request, base64 included](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/model-reference/inference)                                                                         |
| OpenCode Go                        | 12 MiB              | Nothing published. Its edge took 16 MB bodies and refused about 17 MB ([#54784](https://github.com/anomalyco/opencode/issues/54784), [#59067](https://github.com/anomalyco/opencode/issues/59067)) |
| OpenAI-compatible Chat Completions | 64 MiB              | Nothing published for `input_audio`                                                                                                                                                                |
| Codex                              | 64 MiB              | Nothing published for the ChatGPT backend                                                                                                                                                          |

The `clip_budget` reported by a `/shake` listing is the budget of the session's
current model, or Albedo's ceiling when the session has no provider.

The budget is enforced when clips arrive so a request never has to drop an older
clip to make room for a newer one. Dropping an older clip would change an
earlier message and miss the provider's prompt cache from that point on.
`runtime.clips_held` sums the clips carried by the session's next request as its
current model receives them (after `readable_input`), counting each as its
[copy](#copies-a-model-takes-in) when an `image_copies` row exists and at its
original size otherwise. It reads only stored reference sizes and copy rows,
never payloads.

Because compaction omits clips from summarized messages, admission counts an
entry from before the last prepared request only for the clips that request
carried (`context_snapshot.retained_clips`), plus every clip added after it.
Without a request prepared on the current model, such as after a restart or a
model switch, every clip in the history counts until the next request. A clip
that would push the total past the budget is refused:

- A message is refused with 409 `media_budget` for inline images and uploads
  alike by the same `refused_media` check, leaving uploads for the next try. The
  error detail states how much the session holds, the limit, and that `/shake`
  frees room. A new clip counts at full size because no copy exists yet.
- A cell's clips are checked against remaining room. Before its tool calls, the
  loop sums the step's prepared history (excluding compacted messages) and
  passes the room to each call (`extension.Context.clip_room`) minus what
  earlier calls attached. The daemon sends that value in each `execute` message
  as `clip_room`. `show_media` raises when the call's clips do not fit, and the
  python tool holds back excess clips with an `image_errors` entry naming
  `commands.shake`.

Inputs already waiting in the queue are not counted, so two messages queued
behind a running turn can together exceed the budget.

A history can still hold more than the budget after switching to a wire with a
smaller budget, switching to a model sent larger copies or originals, or losing
`ffmpeg`. In that state, `types.within_request_budget` keeps a request's clips
newest first within the budget, replacing older ones with
`[N clip(s) omitted: newer clips fill this request's media budget]`. While the
history remains over budget, every new clip is refused so each request trims the
same way and its prefix stays cached. `runtime`'s wrapper applies
`readable_input` to each message, swaps attachments for copies, then applies the
trim.

Pictures have no byte budget of their own, only their edge and per-image bounds,
and the count in `types.ImageLimits.max_images` when the wire or the model facts
state one (the stricter wins). The same trim, in the same pass, drops the oldest
pictures of a history past that count, counting user pictures, tool result
pictures and compaction frames alike, and newest last within one message. Each
message that loses older pictures gets
`[N image(s) omitted: newer images fill this request's image limit]`. A tool
result keeps its call ID and its text, and the trim leaves the transcript alone,
so a model with a larger count sees them again. Pictures are not refused on
arrival. Dropping one for each new one would break the cached prefix at the
oldest picture on every request, so they go in batches of a tenth of the count.
The batches are counted from the first picture, which leaves the oldest one sent
in place until the next batch goes. A text-only model's `max_images` of 0 is
handled by `readable_input`'s own note instead.

Fireworks limits each Responses request to 32 MiB. The OpenAI extension measures
the whole body before compression, including text and tools. If it exceeds the
limit, the extension rounds the excess up to a multiple of 4 MiB so new
screenshots can share a cached prefix. `types.without_oldest_pictures` leaves
out the oldest pictures and adds
`[N image(s) omitted: request size limit. await commands.shake() lists pictures by transcript row]`
to each affected message. Token counting uses the same rule. The transcript
keeps the pictures. If the text alone exceeds the limit, the provider can still
refuse the request.

A body refused by a provider as too large is compacted and resent just as a
prompt past the context window is
([compaction](compaction.md#request-preparation)). For example, Claude behind
Vertex accepts 30 MB per request, which a session of screenshots passes before
its context window.

### Copies a model takes in

A clip is sent with every request after it, and a model often takes in less of
the clip than the file holds. Because those limits depend on the model rather
than the wire, they live in the `media` section of
[model facts](model-facts.md), read by
[`media_facts`](../packages/albedo_sdk/src/albedo_sdk/media_facts.gleam). A wire
declares only what its protocol carries, including the clip types in `media` and
whether `types.ImageLimits.frame_rate` can request a video frame rate.
[`runtime.upstream`](../apps/albedo/src/albedo/runtime.gleam) fills
`types.ImageLimits.fidelity` from the first `media` entry that matches the
profile's extension, the endpoint's host, and the model, dropping `maxFps` when
the wire cannot send a rate. A model matched by no entry receives its clips
whole and prices them by their size. Everything downstream reads the fidelity
from `ImageLimits`. `maxImages` is looked up on its own: the first matching
entry that states it lowers `types.ImageLimits.max_images`, and a section that
holds only `maxImages` does not hide the fidelity of an entry below it.

A `media` section names each part and leaves out what the model does not have:

```json
{
  "audio": { "sources": ["audio/wav"], "rate": 16000, "kbps": 32 },
  "video": { "edge": 768, "fps": 1, "audio": { "rate": 16000, "kbps": 32 } },
  "maxFps": 24,
  "tokens": { "audioSecond": 32, "frame": 66 }
}
```

- `audio` specifies the clip types copied, plus the copy's sample rate in hertz
  and bitrate in kbps.
- `video` specifies the copy's longest edge in pixels, its default frame rate
  when the request asks for none, and its sound settings.
- `maxFps` specifies the fastest rate a request may ask the model to sample a
  video at.
- `tokens` specifies what a second of audio and a video frame cost.
- `maxImages` specifies how many pictures one request may carry, at least 1.

The shipped entries are:

| Entry          | Matches            | Audio copy                              | Video copy                                                                   | Tokens                        |
| -------------- | ------------------ | --------------------------------------- | ---------------------------------------------------------------------------- | ----------------------------- |
| `gemini-2`     | `gemini-2*` models | Any audio as mono 16 kHz MP3 at 32 kbps | H.264 MP4 at the request's frame rate or 1, within 768 px, with 16 kHz sound | 32 a second, 258 a frame      |
| `gemini`       | `gemini-*` models  | As `gemini-2`                           | As `gemini-2`                                                                | 32 a second, 66 a frame       |
| `audio-copies` | Every other model  | WAV as mono 24 kHz MP3 at 64 kbps       | None                                                                         | None, so priced by their size |

The `fireworks` entry matches the host `api.fireworks.ai` for every profile and
model and holds only `maxImages: 120`. Fireworks' Responses API accepted 120
pictures and refused 121 with a 400 that does not name the cause (measured
2026-12-21).

The `claude-200k` entry holds only `maxImages: 100`. Anthropic documents 100
pictures a request for models with a 200k context window and 600 for the rest,
so `types.anthropic_images` states 600 and this entry lowers it. Claude Opus 5.6
accepted 600 and refused 601 with "too many images and documents: 601 + 0 > 600"
(measured 2026-12-23), so documents would count too. The 100 is documented only.
Bedrock keeps its own count of 100 (20 through Converse), since nothing states
that it takes more.

Both Gemini entries take a `maxFps` of 24, which is the bound Google Cloud's
reference gives `videoMetadata.fps`. Their sources appear in the entries'
provenance. The Gemini 3 figure is measured. With no `mediaResolution` set,
`gemini-3.8-flash-medium` billed 66 tokens a frame on 2026-11-18, read through
the Antigravity extension Albedo had then (matching Google's video page rather
than the 70 tokens on its media resolution page). The Gemini 2 figure is
documented only.

Gemini reduces audio to 16 kbps, merges its channels, and samples video at 1
frame per second unless a request asks for another rate. Gemini 2 counts a 768
px picture tile as 258 tokens, so frames within that edge keep what even high
media resolution reads. OpenAI documents no sample rate for `input_audio`, so
only WAV (the lossless type it reads) is copied, at the 24 kHz its Realtime API
takes, because an MP3 may already hold only what the model hears.

Override an entry by its ID, or add one, in `$ALBEDO_HOME/model-facts.json`. A
new ID goes first, so
`{"id": "mine", "match": {"model": "gemini-3*"}, "media": {...}}` changes what
Gemini 3 models get from the next request. A changed copy has a new profile, so
its clips are encoded again once.

[`runtime/request/media_copies`](../apps/albedo/src/albedo/runtime/request/media_copies.gleam)
swaps each clip for its copy in `runtime`'s request wrapper after the type gate
and before the budget, so every request to the upstream carries the same clips
and the budget counts what is sent. A route's `count` endpoint is not called for
a request carrying clips because each sizing call would upload them again, so
the usage reported by earlier requests and the estimate size it instead.

A clip of at least 256 KiB is copied when its model's facts name a copy for it
and its wire reads the copy's type. The copy is used only when it is a valid
clip of the planned type at most three quarters of the original's size. The
message carrying it gains a note such as
`[1 clip(s) sent re-encoded as 16 kHz mono MP3]`. The transcript, history reads,
the history image route, and stored rows keep the original so a session that
switches to a model taking higher fidelity sends the original again.

Copies are kept in `image_copies`, keyed by the original payload's hash and a
profile naming the encoder version and its bounds, such as `1:mp3:16000:32`. The
table is derived. A row references its source payload, is deleted with it when
`images.release` runs, and is left out of transfers. Any copy that finishes
encoding after its source was released is discarded. A failed encode, an
unreadable copy, and a copy too large to use are also recorded and kept. That
record makes requests on the same model send the same bytes on every turn and
stops `ffmpeg` from retrying clips it cannot shrink.

An encode cut short by its deadline, a signal, or an unwritable scratch
directory says nothing about the clip itself. Its row carries a `retry_at` ten
minutes ahead, the original clip is sent until then, and the next request after
that deadline re-encodes and replaces the row. A copy's payload is read only
while a request body is written. Without `ffmpeg` on the daemon's `PATH`,
nothing is recorded and the clip is sent as is. A later request that finds
`ffmpeg` copies the clip then, which changes that request's prefix once.

[`albedo_sdk/transcode`](../packages/albedo_sdk/src/albedo_sdk/transcode.gleam)
runs `ffmpeg` with a two-minute deadline, killing it at expiration, inside a
per-call scratch directory. Each copy encodes in its own process under an
[`albedo_process/lock`](../packages/albedo_process/src/albedo_process/lock.gleam)
held per copy. A second request needing that copy waits for the first and reads
its row, and cancelling a request does not cancel the encode. At most two
encodes run concurrently across the daemon, each taking the slot its key hashes
to, because a model switch can request copies for every clip in history. A
request that waits past twice the deadline sends an original clip or omits a
picture it could not fit.

## Shake

`/shake` drops media from a session's history for good, and the model calls it
as `await commands.shake(...)`. Without a selector, `/shake` lists each stored
picture and clip once. Each entry reports an ID (the first 8 hex digits of its
payload hash, or more when two payloads share them), its kind, its MIME type,
its size, and every message or tool result row that shows it. `clips_held` and
`clip_budget` report how full the requests are.

Selectors are `audio`, `video`, `image`, `all`, or IDs, where one ID names every
row showing the same bytes. An unknown or ambiguous ID is refused and names the
candidates. Clients reach `/shake` through `GET /sessions/{session_id}/media`
and `POST /sessions/{session_id}/media/shake`, where a refusal returns 409
`shake_refused`.

[`storage/images.shake`](../apps/albedo/src/albedo/records/storage/images.gleam)
rewrites what shows the media in one transaction, the same way compaction elides
evicted tool images:

- Each transcript row loses those images, and its text gains a marker for each,
  such as `[audio/wav clip removed by shake]`. A message left with no images
  becomes plain text.
- Each Python cell result of the session loses them the same way.
- Any legacy fit row scaled from a shaken picture, or from a copy such a row
  made, reverts to its text note so nothing keeps the scaled copies.
- `images.release` then deletes the payloads, their thumbnails, and their
  copies, unless another row, pinned prompt, or cell still names them. A fork
  keeps what it shows until it is shaken too.

[`session_shake`](../apps/albedo/src/albedo/session/routing/session_shake.gleam)
runs in the session actor. It drops the loaded history so the next read loads
the rewritten rows, and notifies clients to read the session and its context
again. While a turn runs, the turn continues with the rewritten history from its
next request, where `RequestBoundary` returns `loop.Reloaded` with the reloaded
entries. Until that boundary, a retry resends the request the step already
built, reading the shaken payloads, so the shake holds back their release
(`State.shaken`) until that boundary or the turn's end. A daemon that stops
between them keeps those payloads. Because a compaction, summary, or background
call reads history without such a boundary, a shake is refused while one runs.

A shake changes earlier messages, so the next request misses the provider's
prompt cache once, and its response reports that miss. A saved compaction cut
covers the user messages it summarized, uploads included. Shaking an upload
already summarized by a compaction changes that message, so the strategy finds
the cut no longer matches and compacts again from the whole history. Tool
results evicted by a compaction have no images left to shake. Because the cut is
a digest rather than a payload reference, it cannot keep a released payload
alive or name one that is gone.

## The kernel

`show_media(source, *sources)` attaches images and clips as bytes or paths,
telling them apart by their headers (`show_image` is the same function). Each
call refuses a file cut short or a clip of a type the model does not read. A
nested `cells.run` passes its attachments on to the outer cell. Plugins attach
either kind with `api.attach_media`, and `rem.show_media(path)` (or
`rem.show_image`) reads one from a remote host up to the same 20 MiB bound.
`files.image(index)` returns an uploaded clip's bytes too. The daemon sends the
model's types to the kernel in each `execute` message as `media`, and the room
left for clips in the session's requests as `clip_room`
([the clip budget](#the-clip-budget)).

### Frame rates

`show_media(..., fps=N)`, `rem.show_media(path, fps=N)`, and
`api.attach_media(data, fps)` ask the model to sample the call's videos at `N`
frames per second. The bound is `types.Fidelity.max_fps`, the `maxFps` of the
model's [media facts](#copies-a-model-takes-in), kept only on wires whose
`types.ImageLimits.frame_rate` reports rate support (the Gemini wires for Vertex
and OpenCode Go's Gemini route). Every other wire has no rate bound. The daemon
sends the bound in each `execute` message as `max_fps`. The call raises and
attaches nothing when the model takes no rate, when `N` is not above 0 or
exceeds the bound, or when any item of the call is a picture or audio.

The frame rate travels with the clip. A base64 result entry is
`{"data": base64, "fps": N}` and a raw part's entry is
`{"clip": digest, "fps": N}`, which
[`blobs`](../apps/albedo/src/albedo/kernel/protocol/blobs.gleam) preserves when
storing the bytes. The daemon reads it with `types.with_fps`, which accepts a
rate above 0 for a video only, and `types.media_refusal` turns an unsupported
rate into an `image_errors` entry. The clip is stored with its rate, so every
later request repeats it.

`types.readable_input` sends a stored rate as is when it falls within the
model's bound. Above the bound, the clip is sent at the bound with
`[1 video sent at 10 fps, this model's most; asked for 20]` in its message. To a
model that takes no rate, the clip goes without one, accompanied by
`[1 video sent without its 5 fps: this model samples at its own rate]`. Only the
call refuses unsupported rates.
[`albedo_gemini/request`](../packages/albedo_gemini/src/albedo_gemini/request.gleam)
`inline_part`, used by Vertex and OpenCode Go to encode clips, sets
`videoMetadata: {fps}` on the clip's part. A video copy is encoded at the rate
its request asks for, or 1 when it asks for none.

## Storage

A clip is stored like an image. Its payload lives in the `images` table under
its content hash, and the transcript row or cell result keeps the packed
`{image, Mime, {stored_data, Hash, Size}, 0, 0, Bytes}`. That layout matches the
one in [Persisted terms](migrations.md#persisted-terms), so no migration runs. A
loaded history reads stored clips lazily, like stored images.

A clip with a frame rate uses `types.Image`'s `Clip` constructor, packed as
`{clip, Mime, Data, 0, 0, Bytes, {clip_options, Fps}}` by
[`image_codec`](../packages/albedo_sdk/src/albedo_sdk/image_codec.gleam). Only
clips with a frame rate use the new layout. Pictures and plain clips keep
`{image, ...}` and the bytes earlier daemons wrote in rows, cell results, inbox
submissions, and compaction fingerprints. The decoder reads both and refuses
options on a picture or audio, or a rate that is not a float above 0.
`image_codec.hashes` finds the payload hash in either format, so deleting a
session releases a clip's payload with it.

A build from before clips reads a stored clip of at most 5 MiB as an image of
its type, which Gemini accepts and other providers refuse. It cannot load a
larger clip. The session's history returns 503 `invalid saved transcript item`,
and a new message is accepted but never sent. Opening the session on a newer
build works for both.

A build from before frame rates cannot read a row or cell result that holds a
clip with a frame rate. Opening the session fails with
`invalid saved transcript item`, and reading the cell fails. Any row that older
build finds unindexed at startup is healed by replacing it with a note that it
could not be read and moving its bytes to `transcript_quarantine`, and a newer
build does not put it back. Rows without a frame rate read as before.

## Clients

The history image route serves a clip with its own `Content-Type`. It ignores
`edge` for a clip, and responds to a `Range: bytes=` request with a 206, which
media players use to seek. The [OpenAPI](../docs/openapi.yaml) `ImageUpload`
enum lists the clip types.

### Raw uploads

`PUT /sessions/{session_id}/uploads/{upload_id}` takes a picture or clip as raw
bytes with `Content-Type` naming the MIME type, avoiding base64 inflation for a
20 MiB clip inside a message.
[`http_uploads`](../apps/albedo/src/albedo/http/sessions/http_uploads.gleam)
admits the route with a body limit of `types.max_clip_bytes`, and
[`media_uploads`](../apps/albedo/src/albedo/records/attachments/media_uploads.gleam)
checks the bytes with `image.media_from_base64` against the declared type before
storing them in `$ALBEDO_HOME/uploads/<session>/<upload_id>`.

A repeat upload with the same bytes returns the existing upload, while different
bytes under that ID return `id_conflict`, even when both arrive concurrently.
Saves to one home take turns under an
[`albedo_process/lock`](../packages/albedo_process/src/albedo_process/lock.gleam),
which also keeps two uploads from both taking the last room under the budget.

A message names an upload with `{"upload": id}` in `images`, beside inline
`{mime_type, data}` entries that ACP clients still send. The web and terminal
clients upload every picture and clip, and the terminal's
[`daemon` client](../cli/internal/daemon/actions.go) keeps the upload IDs on the
message's operation so a resend repeats the same uploads. The message reads and
checks the bytes again at admission so the current model's gate applies.

An upload waits until a message accepted by the session takes it, which deletes
the file. A resend of that message from a client that lost its answer and
uploaded again deletes the file again. A message refused by the session,
including a clip its model cannot read, leaves the upload for the next try.

An unclaimed upload expires a day after it was written. Reads past that expiry
treat it as gone, each new upload deletes expired files first, and the
maintenance sweep deletes the rest. Deleting a session deletes its uploads with
it. Together, pending uploads across every session hold at most 256 MiB, and
uploads past that limit fail with 429 `uploads_full`. A message naming an upload
that is unknown, expired, or already taken fails with 409 `upload_unknown`.

The [web client](web.md) takes clips in the composer and plays them in messages
and tool results with [`Clips.svelte`](../web/src/lib/chat/Clips.svelte). A
clip's marker names its kind (`[Audio #n]` or `[Video #n]`), numbered alongside
the pictures' `[Image #n]` so the model can tell which attachment each marker
refers to. The daemon does not parse markers. Both clients write them, and the
[terminal client](tui.md) titles a clip's card with its kind and type. In the
terminal, Ctrl+V attaches a picture, audio, or video file copied in a file
manager and read from local disk, or falls back to an image on the clipboard.
Over SSH, the clipboard names files on another machine, so only images paste
there.

## Related pages

- [All topics](README.md)
- [Context inspector](context.md)
- [Models](models.md)
- [Model facts](model-facts.md)
- [Kernel](kernel.md)
- [Migrations](migrations.md)
- [Web client](web.md)
