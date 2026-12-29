//! Each v3 block starts with its on-wire payload size as a big-endian u32.
//! Its high bit marks a single checksummed zstd frame.

use crate::{CHUNK_SIZE, Headers, MAX_SOCKET_MESSAGE, Result, read_size};
use ruzstd::{
    decoding::StreamingDecoder,
    encoding::{CompressionLevel, compress_to_vec},
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

const ZSTD: usize = 1 << 31;
// ruzstd's encoder uses a 128 KiB window even for tiny events.
const MAX_WINDOW: u64 = 128 << 10;
const MIN_COMPRESS: usize = 192;

/// Whether the HTTP body already has a non-identity content coding.
pub fn encoded(headers: &Headers) -> bool {
    headers
        .iter()
        .filter(|(name, _)| name.eq_ignore_ascii_case("content-encoding"))
        .flat_map(|(_, value)| value.split(','))
        .map(str::trim)
        .any(|coding| !coding.is_empty() && !coding.eq_ignore_ascii_case("identity"))
}

/// Writes HTTP bytes unchanged or in nonempty blocks of at most `CHUNK_SIZE`.
///
/// # Errors
///
/// Fails when the stream fails.
pub async fn write_body_chunk(
    stream: &mut (impl AsyncWrite + Unpin),
    bytes: &[u8],
    framed: bool,
) -> Result<()> {
    if framed {
        for chunk in bytes.chunks(CHUNK_SIZE) {
            write_block(stream, chunk).await?;
        }
    } else {
        stream.write_all(bytes).await?;
    }
    Ok(())
}

/// Reads at most `CHUNK_SIZE` HTTP bytes within the remaining body budget.
///
/// # Errors
///
/// Fails on a stream error or an empty, malformed or oversized block.
pub async fn read_body_chunk(
    stream: &mut (impl AsyncRead + Unpin),
    framed: bool,
    max: usize,
) -> Result<Option<Vec<u8>>> {
    let max = max.min(CHUNK_SIZE);
    if framed {
        let block = read_block(stream, max).await?;
        if block.as_ref().is_some_and(Vec::is_empty) {
            return Err("empty HTTP body block".into());
        }
        return Ok(block);
    }
    let mut chunk = vec![0; max];
    let count = stream.read(&mut chunk).await?;
    chunk.truncate(count);
    Ok((count != 0).then_some(chunk))
}

/// Writes a single block, using zstd only if the frame is smaller.
///
/// # Errors
///
/// Fails before writing for an oversized block, or when the stream fails.
pub async fn write_block(stream: &mut (impl AsyncWrite + Unpin), bytes: &[u8]) -> Result<()> {
    if bytes.len() > MAX_SOCKET_MESSAGE {
        return Err("block exceeds size limit".into());
    }
    let compressed = (bytes.len() >= MIN_COMPRESS)
        .then(|| compress_to_vec(bytes, CompressionLevel::Fastest))
        .filter(|frame| frame.len() < bytes.len());
    let (flag, payload) = match compressed.as_deref() {
        Some(frame) => (ZSTD, frame),
        None => (0, bytes),
    };
    let prefix = u32::try_from(flag | payload.len())?;
    stream.write_u32(prefix).await?;
    stream.write_all(payload).await?;
    Ok(())
}

/// Reads a block, or `None` only at EOF between blocks.
///
/// # Errors
///
/// Fails on truncation, invalid zstd or a block larger than `max` before or
/// after decompression.
pub async fn read_block(
    stream: &mut (impl AsyncRead + Unpin),
    max: usize,
) -> Result<Option<Vec<u8>>> {
    let Some(prefix) = read_size(stream, u32::MAX as usize).await? else {
        return Ok(None);
    };
    let max = max.min(MAX_SOCKET_MESSAGE);
    let size = prefix & !ZSTD;
    if size > max {
        return Err("block exceeds size limit".into());
    }
    let mut bytes = vec![0; size];
    stream.read_exact(&mut bytes).await?;
    if prefix & ZSTD != 0 {
        bytes = decompress(&bytes, max)?;
    }
    Ok(Some(bytes))
}

fn decompress(frame: &[u8], max: usize) -> Result<Vec<u8>> {
    use std::io::Read;

    let descriptor = *frame.get(4).ok_or("truncated zstd header")?;
    if descriptor & 0x18 != 0 {
        return Err("reserved zstd header bits".into());
    }
    let mut reader = StreamingDecoder::new_with_max_window_size(frame, MAX_WINDOW)?;
    if reader.decoder.content_size() > max as u64 {
        return Err("declared block exceeds size limit".into());
    }
    let mut bytes = Vec::new();
    reader
        .by_ref()
        .take(max as u64 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > max {
        return Err("decoded block exceeds size limit".into());
    }
    let (rest, decoder) = reader.into_parts();
    // A size flag or the single-segment bit means even a declared zero counts.
    let has_size = descriptor & 0xe0 != 0;
    if !rest.is_empty()
        || (has_size && decoder.content_size() != bytes.len() as u64)
        || decoder.get_calculated_checksum() != decoder.get_checksum_from_data()
    {
        return Err("invalid zstd block".into());
    }
    Ok(bytes)
}

#[cfg(all(test, not(target_family = "wasm")))]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #![proptest_config(crate::property::config(100))]

        #[test]
        fn blocks_round_trip_without_expansion(
            seed in prop::collection::vec(any::<u8>(), 1..=1024),
            repeats in prop_oneof![Just(1), 2..=16usize],
            cut in any::<usize>(),
        ) {
            let rt = tokio::runtime::Builder::new_current_thread()
                .build()
                .unwrap();
            rt.block_on(async {
                let bytes = seed.repeat(repeats);
                let mut wire = Vec::new();
                write_block(&mut wire, &bytes).await.unwrap();
                let prefix = u32::from_be_bytes(*wire.first_chunk().unwrap()) as usize;
                assert_eq!(prefix & !ZSTD, wire.len() - 4);
                if prefix & ZSTD != 0 {
                    assert!(wire.len() - 4 < bytes.len());
                } else {
                    assert_eq!(wire[4..], bytes);
                }
                let max = bytes.len();
                let mut reader = wire.as_slice();
                let decoded = read_block(&mut reader, max).await.unwrap();
                assert_eq!(decoded, Some(bytes));
                assert_eq!(read_block(&mut reader, max).await.unwrap(), None);
                assert!(read_block(&mut wire.as_slice(), max - 1).await.is_err());
                let end = 1 + cut % (wire.len() - 1);
                assert!(read_block(&mut &wire[..end], max).await.is_err());
            });
        }

        #[test]
        fn invalid_frames_fail_and_arbitrary_inputs_stay_bounded(
            input in prop::collection::vec(any::<u8>(), 1..256),
            at in any::<usize>(),
            bit in 0..8,
        ) {
            let plain = input.repeat(8);
            let max = plain.len();
            let mut frame = compress_to_vec(&plain[..], CompressionLevel::Fastest);
            let trailing = [frame.as_slice(), &input].concat();
            let mut bad_checksum = frame.clone();
            *bad_checksum.last_mut().unwrap() ^= 1u8 << bit;
            let mut large_window = frame.clone();
            large_window[5] = 0x40; // 256 KiB window
            prop_assert!(decompress(&frame, max - 1).is_err());
            for bytes in [trailing, bad_checksum, large_window] {
                prop_assert!(decompress(&bytes, max).is_err());
            }

            let index = at % frame.len();
            frame[index] ^= 1u8 << bit;
            for bytes in [frame, input] {
                if let Ok(decoded) = decompress(&bytes, max) {
                    prop_assert!(decoded.len() <= max);
                }
            }
        }
    }

    #[tokio::test]
    async fn only_sockets_allow_an_empty_block() {
        let mut wire = Vec::new();
        write_body_chunk(&mut wire, b"", true).await.unwrap();
        assert!(wire.is_empty());
        write_block(&mut wire, b"").await.unwrap();
        assert_eq!(wire, [0; 4]);
        let empty = read_block(&mut wire.as_slice(), 0).await.unwrap();
        assert_eq!(empty, Some(Vec::new()));
        let result = read_body_chunk(&mut wire.as_slice(), true, CHUNK_SIZE).await;
        assert!(result.is_err());
    }
}
