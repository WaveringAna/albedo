//! zstd content coding for paired responses. The bindings ask the daemon for
//! zstd, so a reply crosses the relay compressed, and decode it here, since no
//! browser decodes zstd through `DecompressionStream`. The page sees the
//! decoded representation, as it would from `fetch`.

#[cfg(target_family = "wasm")]
use crate::wire;
#[cfg(not(target_family = "wasm"))]
use albedo_iroh::wire;
use ruzstd::decoding::{BlockDecodingStrategy, FrameDecoder};

/// The largest window a frame may declare; the decoder holds that much
/// history for the response. The daemon compresses with a 64 KiB window
/// (`zstd_params` in `albedo_http_api.erl`), and a daemon from before that
/// limit declared level 1's 512 KiB. This is the CLI's cap
/// (`cli/internal/daemon/connection.go`), so both clients refuse the same frames.
pub const MAX_WINDOW: u64 = 8 << 20;

/// The largest block the format allows. A block header that claims more is
/// corrupt, so the decoder never buffers more than one such block of input.
const MAX_BLOCK: usize = 128 << 10;

const FRAME_MAGIC: u32 = 0xFD2F_B528;
const BLOCK_HEADER: usize = 3;
const CHECKSUM: usize = 4;

/// Adds `accept-encoding: zstd` to a request's headers unless the caller set
/// that header. The daemon codes only whole bodies, never one it streams, so
/// asking cannot hold a streamed response back.
pub fn ask(headers: &mut Vec<(String, String)>) {
    if !headers
        .iter()
        .any(|(name, _)| name.eq_ignore_ascii_case("accept-encoding"))
    {
        headers.push(("accept-encoding".into(), "zstd".into()));
    }
}

/// Whether a response's body is zstd, which is when its `content-encoding`
/// fields, read in order as one list, name zstd and nothing else. When it is,
/// drops `content-encoding` and the `content-length` of the coded bytes, so
/// the headers describe the body the decoder yields. Any other coding list
/// leaves the body and every header as they arrived, as `fetch` does with a
/// coding it cannot decode, so the page never sees partly decoded bytes
/// labeled as decoded.
pub fn coded(headers: &mut Vec<(String, String)>) -> bool {
    let mut codings = headers
        .iter()
        .filter(|(name, _)| name.eq_ignore_ascii_case("content-encoding"))
        .flat_map(|(_, value)| value.split(','))
        .map(str::trim)
        .filter(|coding| !coding.is_empty());
    let zstd = codings
        .next()
        .is_some_and(|coding| coding.eq_ignore_ascii_case("zstd"))
        && codings.next().is_none();
    if zstd {
        headers.retain(|(name, _)| {
            !name.eq_ignore_ascii_case("content-encoding")
                && !name.eq_ignore_ascii_case("content-length")
        });
    }
    zstd
}

/// What reading a response body needs from the stream beneath it.
pub trait Source {
    type Error;
    /// The next HTTP bytes, removing one wire frame if `framed`, or `None` at EOF.
    async fn receive(&mut self, framed: bool) -> Result<Option<Vec<u8>>, Self::Error>;
    /// Whether the request was canceled.
    fn canceled(&self) -> bool;
    /// Lets the page run before more decoding.
    async fn pause(&mut self);
}

/// Decoding steps between pauses. Each frame header, block, or skipped piece
/// is one step, so a run of tiny blocks cannot keep the page busy.
const PAUSE_STEPS: u32 = 256;

/// Decoded bytes between pauses, so large blocks also share the page.
pub(super) const PAUSE_BYTES: usize = 1 << 20;

/// The decoding done since the last pause.
#[derive(Default)]
struct Work {
    steps: u32,
    bytes: usize,
}

/// Why a body read stopped short of the body's end.
#[derive(Debug)]
pub enum Stop<E> {
    /// The request was canceled.
    Canceled,
    /// The coded body is not one the decoder accepts.
    Invalid,
    /// The stream beneath failed.
    Source(E),
    /// An earlier read already stopped.
    Failed,
}

/// A response body as the page reads it: the bytes as they arrive, or
/// decoded when the response is zstd. The bindings read every paired body
/// through this, and so do the helper's tests.
pub struct Body {
    state: State,
    work: Work,
}

enum State {
    Identity { framed: bool },
    Zstd(Box<Decoder>),
    Ended,
    Failed,
}

impl Body {
    /// The body of a response with `headers`, which [`coded`] adjusts.
    pub fn new(headers: &mut Vec<(String, String)>, compressed: bool) -> Self {
        let state = if coded(headers) {
            State::Zstd(Box::default())
        } else {
            State::Identity {
                framed: compressed && !wire::encoded(headers),
            }
        };
        Self {
            state,
            work: Work::default(),
        }
    }

    /// The next bytes of the body, or `None` at its end. Decoded output is
    /// never empty. Once the request is canceled, every read fails. The
    /// decoder is dropped as soon as the body ends, fails, or is canceled.
    /// Decoding pauses every [`PAUSE_STEPS`] steps or [`PAUSE_BYTES`] bytes,
    /// counted across reads.
    pub async fn read<S: Source>(
        &mut self,
        source: &mut S,
    ) -> Result<Option<Vec<u8>>, Stop<S::Error>> {
        let result = self.next(source).await;
        match &result {
            Ok(Some(_)) => {}
            Ok(None) => self.state = State::Ended,
            Err(_) => self.state = State::Failed,
        }
        result
    }

    async fn next<S: Source>(&mut self, source: &mut S) -> Result<Option<Vec<u8>>, Stop<S::Error>> {
        let Self { state, work } = self;
        loop {
            if source.canceled() {
                return Err(Stop::Canceled);
            }
            if work.steps >= PAUSE_STEPS || work.bytes >= PAUSE_BYTES {
                *work = Work::default();
                source.pause().await;
                continue;
            }
            let decoder = match state {
                State::Identity { framed } => {
                    let bytes = source.receive(*framed).await.map_err(Stop::Source)?;
                    if *framed {
                        work.steps += 1;
                        work.bytes += bytes.as_ref().map_or(0, Vec::len);
                    }
                    return Ok(bytes);
                }
                State::Zstd(decoder) => decoder,
                State::Ended => return Ok(None),
                State::Failed => return Err(Stop::Failed),
            };
            match decoder.next() {
                Ok(Some(bytes)) => {
                    work.steps += 1;
                    work.bytes += bytes.len();
                    if !bytes.is_empty() {
                        return Ok(Some(bytes));
                    }
                    continue;
                }
                Ok(None) => {}
                Err(Invalid) => return Err(Stop::Invalid),
            }
            match source.receive(false).await.map_err(Stop::Source)? {
                Some(bytes) => decoder.push(&bytes),
                None => {
                    return decoder
                        .finish()
                        .map(|()| None)
                        .map_err(|Invalid| Stop::Invalid);
                }
            }
        }
    }
}

/// A coded body that is not a zstd stream this decoder accepts: corrupt,
/// truncated, empty, failing its checksum or declared size, or declaring a
/// window larger than [`MAX_WINDOW`].
#[derive(Debug)]
pub struct Invalid;

enum Step {
    /// Between frames: the next bytes are a frame header.
    Frame,
    /// Inside a skippable frame, with this many bytes left to discard.
    Skip { remaining: u32 },
    /// Inside a frame.
    Block,
}

/// What the current frame's header declared, and what it has produced.
#[derive(Default)]
struct Frame {
    checksum: bool,
    size: Option<u64>,
    produced: u64,
}

/// Decodes a zstd stream that arrives in pieces of any size. Feed input with
/// [`push`](Self::push) and take output with [`next`](Self::next), which
/// decodes at most one block per call. The format allows a block 128 KiB of
/// output, but ruzstd checks a compressed block's output only while it runs
/// sequences: its literals may claim up to the 20-bit size field's 1 MiB, and
/// its sequences may add 128 KiB more. The decoder therefore holds at most the
/// frame's window, one block of input, and about 1.1 MiB of one block's
/// output, and one call returns at most the window and that output.
pub struct Decoder {
    frames: FrameDecoder,
    /// Input received and not yet decoded starts at `start`.
    input: Vec<u8>,
    start: usize,
    step: Step,
    frame: Frame,
    /// Whether a zstd frame has begun. A coded body holds at least one.
    started: bool,
}

impl Default for Decoder {
    fn default() -> Self {
        Self::new()
    }
}

impl Decoder {
    pub fn new() -> Self {
        let mut frames = FrameDecoder::new();
        frames.set_max_window_size(MAX_WINDOW);
        Self {
            frames,
            input: Vec::new(),
            start: 0,
            step: Step::Frame,
            frame: Frame::default(),
            started: false,
        }
    }

    fn rest(&self) -> &[u8] {
        &self.input[self.start..]
    }

    pub fn push(&mut self, bytes: &[u8]) {
        // Compact once per refill rather than once per block.
        self.input.drain(..self.start);
        self.start = 0;
        self.input.extend_from_slice(bytes);
    }

    /// Decodes the next frame header or block. `Ok(None)` means the input
    /// holds no complete one yet; `Ok(Some(bytes))` may be empty, since the
    /// decoder keeps the frame's last window until the frame ends.
    pub fn next(&mut self) -> Result<Option<Vec<u8>>, Invalid> {
        match self.step {
            Step::Frame => self.frame(),
            Step::Skip { remaining } => Ok(self.skip(remaining)),
            Step::Block => self.block(),
        }
    }

    /// Checks the end of the stream: it must end between frames, after at
    /// least one frame. A frame that decodes to nothing counts.
    pub fn finish(&self) -> Result<(), Invalid> {
        match (&self.step, self.rest().is_empty(), self.started) {
            (Step::Frame, true, true) => Ok(()),
            _ => Err(Invalid),
        }
    }

    fn frame(&mut self) -> Result<Option<Vec<u8>>, Invalid> {
        let Some(magic) = self.rest().first_chunk::<4>() else {
            return Ok(None);
        };
        let magic = u32::from_le_bytes(*magic);
        if magic & 0xFFFF_FFF0 == 0x184D_2A50 {
            // A skippable frame: a length, then that many bytes to ignore,
            // discarded as they arrive.
            let Some(&[a, b, c, d]) = self.rest().get(4..8) else {
                return Ok(None);
            };
            self.start += 8;
            self.step = Step::Skip {
                remaining: u32::from_le_bytes([a, b, c, d]),
            };
            return Ok(Some(Vec::new()));
        }
        if magic != FRAME_MAGIC {
            return Err(Invalid);
        }
        let Some(&descriptor) = self.rest().get(4) else {
            return Ok(None);
        };
        let single_segment = descriptor & 0x20 != 0;
        let content_size = match descriptor >> 6 {
            0 => usize::from(single_segment),
            1 => 2,
            2 => 4,
            _ => 8,
        };
        let dictionary = [0, 1, 2, 4][usize::from(descriptor & 3)];
        let length = 5 + usize::from(!single_segment) + dictionary + content_size;
        if self.rest().len() < length {
            return Ok(None);
        }
        self.frames
            .reset(&self.input[self.start..][..length])
            .map_err(|_| Invalid)?;
        self.start += length;
        self.step = Step::Block;
        self.started = true;
        self.frame = Frame {
            checksum: descriptor & 4 != 0,
            size: (content_size > 0).then(|| self.frames.content_size()),
            produced: 0,
        };
        Ok(Some(Vec::new()))
    }

    fn skip(&mut self, remaining: u32) -> Option<Vec<u8>> {
        let count = self.rest().len().min(remaining as usize);
        if count == 0 && remaining > 0 {
            return None;
        }
        self.start += count;
        let remaining = remaining - count as u32;
        self.step = if remaining == 0 {
            Step::Frame
        } else {
            Step::Skip { remaining }
        };
        Some(Vec::new())
    }

    fn block(&mut self) -> Result<Option<Vec<u8>>, Invalid> {
        let Some(header) = self.rest().first_chunk::<BLOCK_HEADER>() else {
            return Ok(None);
        };
        let header = u32::from_le_bytes([header[0], header[1], header[2], 0]);
        let last = header & 1 != 0;
        let size = (header >> 3) as usize;
        let body = match (header >> 1) & 3 {
            0 | 2 => size,
            1 => 1,
            _ => return Err(Invalid),
        };
        if size > MAX_BLOCK {
            return Err(Invalid);
        }
        let checksum = last && self.frame.checksum;
        let length = BLOCK_HEADER + body + if checksum { CHECKSUM } else { 0 };
        if self.rest().len() < length {
            return Ok(None);
        }
        let mut source = &self.input[self.start..][..length];
        self.frames
            .decode_blocks(&mut source, BlockDecodingStrategy::UptoBlocks(1))
            .map_err(|_| Invalid)?;
        if !source.is_empty() {
            return Err(Invalid);
        }
        self.start += length;
        let output = self.frames.collect().unwrap_or_default();
        self.frame.produced += output.len() as u64;
        if self
            .frame
            .size
            .is_some_and(|size| self.frame.produced > size)
        {
            return Err(Invalid);
        }
        if last {
            // The last block's output includes the frame's held window, so
            // the whole frame has now passed through the checksum.
            if checksum
                && self.frames.get_calculated_checksum() != self.frames.get_checksum_from_data()
            {
                return Err(Invalid);
            }
            if self
                .frame
                .size
                .is_some_and(|size| self.frame.produced != size)
            {
                return Err(Invalid);
            }
            self.step = Step::Frame;
        }
        Ok(Some(output))
    }
}

#[cfg(all(test, not(target_family = "wasm")))]
mod tests {
    use super::{
        Body, Decoder, Invalid, MAX_BLOCK, MAX_WINDOW, PAUSE_BYTES, PAUSE_STEPS, Source, State,
        Stop, ask,
    };
    use proptest::prelude::*;
    use ruzstd::encoding::{CompressionLevel, compress_to_vec};

    /// The most one block decodes to: 1 MiB of literals and a block of
    /// sequence output, as the decoder's documentation states.
    const MAX_BLOCK_OUTPUT: usize = (1 << 20) + MAX_BLOCK;

    fn block_on<F: std::future::Future>(future: F) -> F::Output {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(future)
    }

    /// The window, in bytes, that a frame's window descriptor declares.
    fn window(descriptor: u8) -> usize {
        let base = 1usize << (10 + (descriptor >> 3));
        base + base / 8 * usize::from(descriptor & 7)
    }

    #[derive(Clone, Debug)]
    enum ContentPiece {
        Run(usize),
        Text(String),
        Numbered { word: String, count: usize },
    }

    #[derive(Clone, Debug)]
    struct BlockPlan {
        splits: Vec<usize>,
        trailing_empty: usize,
    }

    fn text(max: usize) -> impl Strategy<Value = String> {
        const PIECES: &[&str] = &[
            "a",
            "Z",
            "0",
            "-",
            "_",
            ".",
            "/",
            " ",
            "\"",
            "\\",
            "\0",
            "\n",
            "\t",
            "\u{7f}",
            ",",
            ":",
            "{",
            "}",
            "é",
            "→",
            "\u{1f600}",
            "\u{2028}",
            "%",
            "=",
        ];
        prop::collection::vec(prop::sample::select(PIECES), 0..=max)
            .prop_map(|pieces| pieces.concat())
    }

    /// Text that compresses, with runs that become RLE blocks.
    fn content_strategy() -> impl Strategy<Value = Vec<ContentPiece>> {
        let piece = prop_oneof![
            (0usize..3 * MAX_BLOCK).prop_map(ContentPiece::Run),
            text(400).prop_map(ContentPiece::Text),
            (text(12), 0usize..2000)
                .prop_map(|(word, count)| ContentPiece::Numbered { word, count }),
        ];
        prop::collection::vec(piece, 0..8)
    }

    fn render_content(pieces: &[ContentPiece]) -> Vec<u8> {
        let mut bytes = Vec::new();
        for piece in pieces {
            match piece {
                ContentPiece::Run(len) => bytes.extend(std::iter::repeat_n(b'x', *len)),
                ContentPiece::Text(text) => bytes.extend_from_slice(text.as_bytes()),
                ContentPiece::Numbered { word, count } => {
                    for n in 0..*count {
                        bytes.extend_from_slice(format!("{word}{n},").as_bytes());
                    }
                }
            }
        }
        bytes
    }

    fn block_plan() -> impl Strategy<Value = BlockPlan> {
        (prop::collection::vec(any::<usize>(), 0..=16), 0usize..=3).prop_map(
            |(splits, trailing_empty)| BlockPlan {
                splits,
                trailing_empty,
            },
        )
    }

    fn chunk_plan() -> impl Strategy<Value = Vec<(usize, usize)>> {
        prop::collection::vec((0usize..3, any::<usize>()), 1..=32)
    }

    /// One frame of `content` in raw and RLE blocks of arbitrary sizes, as a
    /// streaming encoder writes it when it flushes after each block, with no
    /// checksum and declaring content size `size`, if any. Returns the frame
    /// and, for each block, where it ends in the frame and how much content
    /// precedes that point.
    fn flushed_frame(
        plan: &BlockPlan,
        content: &[u8],
        descriptor: u8,
        size: Option<u64>,
    ) -> (Vec<u8>, Vec<(usize, usize)>) {
        let mut frame = 0xFD2F_B528u32.to_le_bytes().to_vec();
        frame.push(if size.is_some() { 0xC0 } else { 0 });
        frame.push(descriptor);
        if let Some(size) = size {
            frame.extend_from_slice(&size.to_le_bytes());
        }
        let largest = MAX_BLOCK.min(window(descriptor));
        let mut ends = Vec::new();
        let mut at = 0;
        let mut splits = plan.splits.iter().copied();
        while at < content.len() {
            let remaining = (content.len() - at).min(largest);
            let size = match splits.next() {
                Some(pick) => pick % (remaining + 1),
                None => remaining,
            };
            let piece = &content[at..at + size];
            at += size;
            let last = at == content.len() && plan.trailing_empty == 0;
            let rle = !piece.is_empty() && piece.iter().all(|byte| *byte == piece[0]);
            let header = u32::from(last) | u32::from(rle) << 1 | (size as u32) << 3;
            frame.extend_from_slice(&header.to_le_bytes()[..3]);
            if rle {
                frame.push(piece[0]);
            } else {
                frame.extend_from_slice(piece);
            }
            ends.push((frame.len(), at));
            if last {
                return (frame, ends);
            }
        }
        for step in 0..=plan.trailing_empty {
            let last = step == plan.trailing_empty;
            let header = u32::from(last);
            frame.extend_from_slice(&header.to_le_bytes()[..3]);
            ends.push((frame.len(), at));
        }
        (frame, ends)
    }

    /// Feeds `stream` in arbitrary pieces, and after each piece checks what
    /// came out against `released`: the content that must be out once the
    /// stream up to that offset has arrived.
    fn decode(
        chunks: &[(usize, usize)],
        stream: &[u8],
        released: impl Fn(usize) -> usize,
        content: &[u8],
    ) -> Result<Vec<u8>, Invalid> {
        let mut decoder = Decoder::new();
        let mut out = Vec::new();
        let mut at = 0;
        let mut steps = chunks.iter().copied().cycle();
        while at < stream.len() {
            let (most_idx, size_pick) = steps.next().expect("nonempty chunk plan");
            let most = [3, 64, 70_000][most_idx % 3];
            let size = 1 + (size_pick % (stream.len() - at).min(most));
            decoder.push(&stream[at..at + size]);
            at += size;
            while let Some(bytes) = decoder.next()? {
                out.extend_from_slice(&bytes);
            }
            assert!(
                out.len() >= released(at),
                "held back released output at {at}"
            );
            assert_eq!(out, content[..out.len()]);
        }
        decoder.finish()?;
        Ok(out)
    }

    #[derive(Clone, Debug)]
    struct FlushedFrameSpec {
        pieces: Vec<ContentPiece>,
        plan: BlockPlan,
        descriptor: u8,
        declare_size: bool,
        skippable: Option<Vec<u8>>,
    }

    fn flushed_frame_spec() -> impl Strategy<Value = FlushedFrameSpec> {
        let skippable = prop_oneof![
            2 => Just(None),
            1 => prop::collection::vec(any::<u8>(), 0..20).prop_map(Some),
        ];
        (
            content_strategy(),
            block_plan(),
            0u8..(8 << 3),
            prop_oneof![2 => Just(false), 1 => Just(true)],
            skippable,
        )
            .prop_map(|(pieces, plan, descriptor, declare_size, skippable)| {
                FlushedFrameSpec {
                    pieces,
                    plan,
                    descriptor,
                    declare_size,
                    skippable,
                }
            })
    }

    #[derive(Clone, Debug)]
    struct CodingPart {
        name: &'static str,
        upper_mask: u8,
        lead: &'static str,
        trail: &'static str,
        extra_comma: bool,
        split_field: bool,
        header_name: &'static str,
    }

    fn coding_part() -> impl Strategy<Value = CodingPart> {
        (
            prop::sample::select(&["zstd", "gzip", "br", "identity", "zstd"]),
            any::<u8>(),
            prop::sample::select(&["", " ", "\t"]),
            prop::sample::select(&["", " "]),
            prop_oneof![4 => Just(false), 1 => Just(true)],
            any::<bool>(),
            prop::sample::select(&["content-encoding", "Content-Encoding"]),
        )
            .prop_map(
                |(name, upper_mask, lead, trail, extra_comma, split_field, header_name)| {
                    CodingPart {
                        name,
                        upper_mask,
                        lead,
                        trail,
                        extra_comma,
                        split_field,
                        header_name,
                    }
                },
            )
    }

    /// Chunks handed out one per receive, and a cancel switch.
    struct Chunks {
        chunks: std::collections::VecDeque<Vec<u8>>,
        canceled: bool,
        pauses: usize,
    }

    impl Source for Chunks {
        type Error = ();

        async fn receive(&mut self, framed: bool) -> Result<Option<Vec<u8>>, ()> {
            assert!(!framed);
            Ok(self.chunks.pop_front())
        }

        fn canceled(&self) -> bool {
            self.canceled
        }

        async fn pause(&mut self) {
            self.pauses += 1;
        }
    }

    fn zstd_body() -> Body {
        let mut headers = vec![("content-encoding".to_owned(), "zstd".to_owned())];
        Body::new(&mut headers, true)
    }

    proptest! {
        #![proptest_config(crate::property::config(200))]

        #[test]
        fn flushed_frames_decode_whatever_the_pieces(
            specs in prop::collection::vec(flushed_frame_spec(), 1..=3),
            chunks in chunk_plan(),
        ) {
            let mut stream = Vec::new();
            let mut content = Vec::new();
            // Each flushed block's content is released once its block has
            // arrived, except the frame's last window, held until the frame
            // ends.
            let mut points = Vec::new();
            for spec in specs {
                let piece = render_content(&spec.pieces);
                let size = spec.declare_size.then_some(piece.len() as u64);
                let (frame, ends) = flushed_frame(&spec.plan, &piece, spec.descriptor, size);
                let (base, frame_start) = (content.len(), stream.len());
                let total = piece.len();
                for (end, before) in ends {
                    let held = if end == frame.len() {
                        0
                    } else {
                        window(spec.descriptor)
                    };
                    points.push((
                        frame_start + end,
                        base + before.saturating_sub(held).min(total),
                    ));
                }
                stream.extend_from_slice(&frame);
                content.extend_from_slice(&piece);
                if let Some(skipped) = spec.skippable {
                    stream.extend_from_slice(&(0x184D_2A53u32).to_le_bytes());
                    stream.extend_from_slice(&(skipped.len() as u32).to_le_bytes());
                    stream.extend_from_slice(&skipped);
                }
            }
            let released = |at: usize| {
                points
                    .iter()
                    .filter(|(end, _)| *end <= at)
                    .map(|(_, out)| *out)
                    .max()
                    .unwrap_or(0)
            };
            prop_assert_eq!(decode(&chunks, &stream, released, &content).unwrap(), content);
        }

        #[test]
        fn a_truncated_stream_is_refused(
            pieces in content_strategy(),
            use_compressed in any::<bool>(),
            plan in block_plan(),
            cut_pick in any::<usize>(),
            chunks in chunk_plan(),
        ) {
            let content = render_content(&pieces);
            let stream = if use_compressed {
                compress_to_vec(content.as_slice(), CompressionLevel::Fastest)
            } else {
                flushed_frame(&plan, &content, 7 << 3, None).0
            };
            let cut = 1 + (cut_pick % (stream.len() - 1));
            let result = decode(&chunks, &stream[..cut], |_| 0, &content);
            prop_assert!(
                result.is_err(),
                "decoded a stream cut at {cut} of {}",
                stream.len()
            );
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(60))]

        #[test]
        fn compressed_frames_decode_whatever_the_pieces(
            piece_lists in prop::collection::vec(content_strategy(), 1..=3),
            chunks in chunk_plan(),
        ) {
            let mut stream = Vec::new();
            let mut content = Vec::new();
            let mut ends = Vec::new();
            for pieces in piece_lists {
                let piece = render_content(&pieces);
                stream.extend(compress_to_vec(piece.as_slice(), CompressionLevel::Fastest));
                content.extend_from_slice(&piece);
                ends.push((stream.len(), content.len()));
            }
            let released = |at: usize| {
                ends.iter()
                    .filter(|(end, _)| *end <= at)
                    .map(|(_, out)| *out)
                    .max()
                    .unwrap_or(0)
            };
            prop_assert_eq!(decode(&chunks, &stream, released, &content).unwrap(), content);
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(50))]

        #[test]
        fn a_window_past_the_limit_is_refused(
            content in prop::collection::vec(any::<u8>(), 0..100),
            plan in block_plan(),
            chunks in chunk_plan(),
        ) {
            // Exactly 8 MiB, then the next window the descriptor can name.
            let (largest, past) = ((23 - 10) << 3, ((23 - 10) << 3) | 1);
            prop_assert_eq!(window(largest) as u64, MAX_WINDOW);
            let (frame, _) = flushed_frame(&plan, &content, largest, None);
            prop_assert_eq!(decode(&chunks, &frame, |_| 0, &content).unwrap(), content.as_slice());
            let (frame, _) = flushed_frame(&plan, &content, past, None);
            prop_assert!(decode(&chunks, &frame, |_| 0, &content).is_err());
        }

        #[test]
        fn a_skippable_frame_is_discarded_as_it_arrives(
            length in (1u32 << 20)..=u32::MAX,
            pieces in prop::collection::vec((1usize..=40_000, any::<u8>()), 1..=32),
        ) {
            let mut decoder = Decoder::new();
            decoder.push(&0x184D_2A5Fu32.to_le_bytes());
            decoder.push(&length.to_le_bytes());
            let mut sent = 0;
            let mut steps = pieces.into_iter().cycle();
            while sent < 1 << 20 {
                let (size, fill) = steps.next().unwrap();
                let piece = vec![fill; size];
                sent += piece.len();
                decoder.push(&piece);
                while decoder.next().unwrap().is_some() {}
                prop_assert!(decoder.rest().is_empty(), "kept skipped bytes");
            }
            // The stream ended inside the skippable frame.
            prop_assert!(decoder.finish().is_err());
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(100))]

        #[test]
        fn frames_that_fail_their_checks_are_refused(
            pieces in content_strategy(),
            flip_at in 0usize..4,
            flip_bit in 0u8..8,
            delta in 1u64..=300,
            add_not_sub in any::<bool>(),
            plan in block_plan(),
            chunks in chunk_plan(),
        ) {
            let content = render_content(&pieces);
            // The encoder writes a checksum; flip one of its bits.
            let mut stream = compress_to_vec(content.as_slice(), CompressionLevel::Fastest);
            prop_assert_ne!(stream[4] & 4, 0, "the encoder wrote no checksum");
            let at = stream.len() - 1 - flip_at;
            stream[at] ^= 1 << flip_bit;
            prop_assert!(decode(&chunks, &stream, |_| 0, &content).is_err());

            // A declared content size that the blocks do not match.
            let actual = content.len() as u64;
            let wrong = if add_not_sub || actual < delta {
                actual + delta
            } else {
                actual - delta
            };
            let (frame, _) = flushed_frame(&plan, &content, 7 << 3, Some(wrong));
            prop_assert!(decode(&chunks, &frame, |_| 0, &content).is_err());
        }

        #[test]
        fn a_canceled_body_yields_nothing_more_and_drops_its_decoder(
            content in prop::collection::vec(any::<u8>(), 2000..22_000),
            plan in block_plan(),
            reads_before_cancel in 0usize..3,
        ) {
            block_on(async {
                // Many small blocks in one chunk, so the decoder holds
                // complete blocks it has not decoded yet.
                let (frame, _) = flushed_frame(&plan, &content, 0, None);
                let mut source = Chunks {
                    chunks: [frame].into(),
                    canceled: false,
                    pauses: 0,
                };
                let mut body = zstd_body();
                for _ in 0..reads_before_cancel {
                    let _ = body.read(&mut source).await;
                }
                source.canceled = true;
                for _ in 0..3 {
                    assert!(matches!(
                        body.read(&mut source).await,
                        Err(Stop::Canceled | Stop::Failed)
                    ));
                    assert!(!matches!(body.state, State::Zstd(_)), "kept the decoder");
                }
            });
        }

        #[test]
        fn a_finished_or_failed_body_drops_its_decoder(
            pieces in content_strategy(),
            corrupt in any::<bool>(),
            cut_pick in any::<usize>(),
            chunk_size in 1usize..=9000,
        ) {
            block_on(async {
                let content = render_content(&pieces);
                let mut stream = compress_to_vec(content.as_slice(), CompressionLevel::Fastest);
                if corrupt {
                    stream.truncate(cut_pick % stream.len());
                }
                let mut source = Chunks {
                    chunks: stream.chunks(chunk_size).map(<[u8]>::to_vec).collect(),
                    canceled: false,
                    pauses: 0,
                };
                let mut body = zstd_body();
                let mut out = Vec::new();
                let end = loop {
                    match body.read(&mut source).await {
                        Ok(Some(bytes)) => out.extend_from_slice(&bytes),
                        other => break other,
                    }
                };
                assert_eq!(end.is_err(), corrupt);
                assert!(!matches!(body.state, State::Zstd(_)), "kept the decoder");
                // Later reads repeat the outcome.
                assert_eq!(body.read(&mut source).await.is_err(), corrupt);
            });
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(20))]

        #[test]
        fn one_step_decodes_at_most_one_block(
            descriptor in 0u8..=(13 << 3),
            block_literals in prop::collection::vec(1u32..((1 << 20) - 1), 1..=12),
        ) {
            // Compressed blocks of RLE literals and no sequences. Each claims
            // up to the literals field's limit, past the format's block size,
            // which ruzstd does not check for such a block.
            let mut frame = 0xFD2F_B528u32.to_le_bytes().to_vec();
            frame.extend_from_slice(&[0, descriptor]);
            let blocks = block_literals.len();
            let mut total = 0;
            for (n, literals) in block_literals.into_iter().enumerate() {
                total += literals as usize;
                let last = u32::from(n + 1 == blocks);
                let header = last | 2 << 1 | 5 << 3;
                frame.extend_from_slice(&header.to_le_bytes()[..3]);
                frame.push((1 | 3 << 2 | (literals & 0xF) << 4) as u8);
                frame.push((literals >> 4) as u8);
                frame.push((literals >> 12) as u8);
                frame.extend_from_slice(&[b'a', 0]);
            }
            let mut decoder = Decoder::new();
            decoder.push(&frame);
            let mut out = 0;
            while let Some(bytes) = decoder.next().unwrap() {
                prop_assert!(bytes.len() <= window(descriptor) + MAX_BLOCK_OUTPUT);
                out += bytes.len();
            }
            decoder.finish().unwrap();
            prop_assert_eq!(out, total);
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(300))]

        #[test]
        fn corrupt_streams_never_decode_to_other_bytes(
            pieces in content_strategy(),
            edits in prop::collection::vec((any::<usize>(), any::<u8>()), 1..=4),
            chunk_size in 1usize..=5000,
        ) {
            let content = render_content(&pieces);
            let mut stream = compress_to_vec(content.as_slice(), CompressionLevel::Fastest);
            for (at, byte) in edits {
                let at = at % stream.len();
                stream[at] = byte;
            }
            // A changed stream may still be a valid one, such as a frame that
            // declares a different window, but then its checksum holds and it
            // decodes to the same content. It must not panic either way.
            let mut decoder = Decoder::new();
            let mut out = Vec::new();
            for piece in stream.chunks(chunk_size) {
                decoder.push(piece);
                loop {
                    match decoder.next() {
                        Ok(Some(bytes)) => out.extend_from_slice(&bytes),
                        Ok(None) => break,
                        Err(Invalid) => return Ok(()),
                    }
                }
            }
            if decoder.finish().is_ok() {
                prop_assert!(out == content, "decoded a corrupt stream to other bytes");
            }
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(30))]

        #[test]
        fn decoding_pauses_between_batches_of_steps(
            blocks in prop::collection::vec((0usize..3000, 0usize..MAX_BLOCK), 1..=30),
        ) {
            block_on(async {
                // Runs of empty blocks, which decode to nothing, between blocks
                // of a 128 KiB window's worth of content, all in one chunk.
                let mut frame = 0xFD2F_B528u32.to_le_bytes().to_vec();
                frame.extend_from_slice(&[0, 7 << 3]);
                let (mut steps, mut content) = (1, Vec::new());
                let total_blocks = blocks.len();
                for (n, (empty, size)) in blocks.into_iter().enumerate() {
                    for _ in 0..empty {
                        frame.extend_from_slice(&[0, 0, 0]);
                    }
                    let last = n + 1 == total_blocks;
                    let header = u32::from(last) | 1 << 1 | (size as u32) << 3;
                    frame.extend_from_slice(&header.to_le_bytes()[..3]);
                    frame.push(b'z');
                    content.extend(std::iter::repeat_n(b'z', size));
                    steps += empty + 1;
                }
                let mut source = Chunks {
                    chunks: [frame].into(),
                    canceled: false,
                    pauses: 0,
                };
                let mut body = zstd_body();
                let mut out = Vec::new();
                while let Some(bytes) = body.read(&mut source).await.unwrap() {
                    out.extend_from_slice(&bytes);
                }
                assert!(out == content);
                let least = (steps / PAUSE_STEPS as usize).max(content.len() / PAUSE_BYTES);
                assert!(
                    source.pauses + 1 >= least,
                    "{} pauses for {steps} steps",
                    source.pauses
                );
            });
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(1000))]

        #[test]
        fn requests_ask_for_zstd_unless_they_name_a_coding(
            headers in prop::collection::vec(
                (
                    prop::sample::select(&["Accept", "accept-encoding", "Accept-Encoding", "x-other"]),
                    prop::sample::select(&["identity", "zstd", "text/event-stream", ""]),
                ),
                0..4,
            ),
        ) {
            let before: Vec<(String, String)> = headers
                .iter()
                .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
                .collect();
            let mut asked = before.clone();
            ask(&mut asked);
            let named = before
                .iter()
                .any(|(name, _)| name.eq_ignore_ascii_case("accept-encoding"));
            let mut expected = before.clone();
            if !named {
                expected.push(("accept-encoding".to_owned(), "zstd".to_owned()));
            }
            prop_assert_eq!(asked, expected);
        }
    }

    proptest! {
        #![proptest_config(crate::property::config(500))]

        #[test]
        fn only_a_sole_zstd_coding_is_decoded(
            parts in prop::collection::vec(coding_part(), 0..4),
            compressed in any::<bool>(),
        ) {
            let codings: Vec<&str> = parts.iter().map(|part| part.name).collect();
            let mut headers = vec![
                ("content-type".to_owned(), "application/json".to_owned()),
                ("Content-Length".to_owned(), "12".to_owned()),
            ];
            let mut field = String::new();
            for (n, part) in parts.iter().enumerate() {
                let coding: String = part
                    .name
                    .chars()
                    .enumerate()
                    .map(|(i, c)| {
                        if i < 8 && ((part.upper_mask >> i) & 1) != 0 {
                            c.to_ascii_uppercase()
                        } else {
                            c
                        }
                    })
                    .collect();
                field.push_str(part.lead);
                field.push_str(&coding);
                field.push_str(part.trail);
                if part.extra_comma {
                    field.push_str(", ");
                }
                if n + 1 < parts.len() {
                    if part.split_field {
                        headers.push((part.header_name.to_owned(), std::mem::take(&mut field)));
                    } else {
                        field.push(',');
                    }
                }
            }
            if !parts.is_empty() {
                headers.push(("content-encoding".to_owned(), field));
            }
            let before = headers.clone();
            let sole = codings == ["zstd"];
            let body = Body::new(&mut headers, compressed);
            prop_assert_eq!(matches!(body.state, State::Zstd(_)), sole, "{:?}", before);
            let framed = matches!(body.state, State::Identity { framed: true });
            let identity = codings.iter().all(|name| *name == "identity");
            prop_assert_eq!(framed, compressed && identity, "{:?}", before);
            if sole {
                prop_assert_eq!(
                    headers,
                    vec![("content-type".to_owned(), "application/json".to_owned())]
                );
            } else {
                prop_assert_eq!(headers, before);
            }
        }
    }

    #[test]
    fn empty_and_skippable_only_bodies_follow_frame_rules() {
        // A coded body must hold a frame; a skippable frame is not one.
        assert!(Decoder::new().finish().is_err());
        let mut skipped = 0x184D_2A50u32.to_le_bytes().to_vec();
        skipped.extend_from_slice(&0u32.to_le_bytes());
        let chunks = [(2, usize::MAX)];
        assert!(decode(&chunks, &skipped, |_| 0, &[]).is_err());
        // A frame of nothing is a complete, empty body.
        let empty = compress_to_vec(&[][..], CompressionLevel::Fastest);
        assert_eq!(decode(&chunks, &empty, |_| 0, &[]).unwrap(), b"");
        let plan = BlockPlan {
            splits: vec![],
            trailing_empty: 0,
        };
        let (empty, _) = flushed_frame(&plan, &[], 0, Some(0));
        assert_eq!(decode(&chunks, &empty, |_| 0, &[]).unwrap(), b"");
    }
}
