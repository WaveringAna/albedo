use http::Uri;

pub fn valid_path(uri: &Uri) -> bool {
    if uri.authority().is_some() || uri.scheme().is_some() {
        return false;
    }
    let Some(path) = uri.path().strip_prefix('/') else {
        return false;
    };
    // Route separators and dot segments must have the same meaning at both hops.
    path.split('/').all(|segment| {
        !segment.is_empty() && segment != "." && segment != ".." && path_segment_allowed(segment)
    })
}

fn path_segment_allowed(segment: &str) -> bool {
    let mut bytes = segment.as_bytes().iter().copied();
    while let Some(byte) = bytes.next() {
        if byte.is_ascii_alphanumeric() || b"-_.~:@".contains(&byte) {
            continue;
        }
        if byte != b'%' {
            return false;
        }
        let Some((first, second)) = bytes.next().zip(bytes.next()) else {
            return false;
        };
        let Some((upper, lower)) = (first as char)
            .to_digit(16)
            .zip((second as char).to_digit(16))
        else {
            return false;
        };
        if !escapable((upper * 16 + lower) as u8) {
            return false;
        }
    }
    true
}

/// Whether a byte may be written as `%XX`. A file name can hold any printable
/// character, so those pass. The ones that would change what the path means
/// at the next hop do not: a separator, a dot, the start of a query or a
/// fragment, and `%`, which a second decode would turn into another escape.
fn escapable(byte: u8) -> bool {
    match byte {
        b'.' | b'/' | b'\\' | b'%' | b'?' | b'#' => false,
        b' '..=b'~' | 0x80..=0xff => true,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::valid_path;
    use http::Uri;
    use proptest::prelude::*;
    use std::str::FromStr;

    /// Decodes each `%XX` escape once; other bytes pass through.
    fn percent_decode(segment: &str) -> Vec<u8> {
        let bytes = segment.as_bytes();
        let mut out = Vec::new();
        let mut i = 0;
        while i < bytes.len() {
            let escape = bytes
                .get(i + 1..i + 3)
                .and_then(|hex| u8::from_str_radix(std::str::from_utf8(hex).ok()?, 16).ok());
            match (bytes[i], escape) {
                (b'%', Some(byte)) => {
                    out.push(byte);
                    i += 3;
                }
                (byte, _) => {
                    out.push(byte);
                    i += 1;
                }
            }
        }
        out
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

    fn string_from(
        alphabet: &'static [u8],
        min: usize,
        max: usize,
    ) -> impl Strategy<Value = String> {
        prop::collection::vec(prop::sample::select(alphabet), min..=max)
            .prop_map(|bytes| String::from_utf8(bytes).expect("ASCII alphabet"))
    }

    fn segment() -> impl Strategy<Value = String> {
        const TRICKY: &[&str] = &[
            "..", ".", "", "%2e", "%2E", "%2e%2e", ".%2e", "%2F", "%2f", "%252e", "%252F", "%5C",
            "%3F", "%23", "%00", "%", "%2", "%zz", "%20", "%2B", "%3A", "%40", "%C3%A9", "%ff",
            "a%2Fb", "~", "-_.~:@", "é", "\u{2028}", "a b", "a?b", "a#b", "a\\b", "a;b", "...",
            ".a", "a.",
        ];
        prop_oneof![
            1 => prop::sample::select(TRICKY).prop_map(str::to_owned),
            1 => (1usize..=5000).prop_map(|len| "a".repeat(len)),
            1 => text(8),
            1 => string_from(b"abcXYZ019-_.~:@%2eEfF", 1, 12),
            2 => string_from(b"abcdefghijklmnopqrstuvwxyz0123456789", 1, 12),
        ]
    }

    fn valid_segment() -> impl Strategy<Value = String> {
        let token = prop_oneof![
            4 => prop::sample::select(
                b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~:@",
            )
            .prop_map(|byte| char::from(byte).to_string()),
            1 => (any::<u8>(), any::<bool>())
                .prop_filter("escapable byte", |(byte, _)| super::escapable(*byte))
                .prop_map(|(byte, upper)| {
                    if upper {
                        format!("%{byte:02X}")
                    } else {
                        format!("%{byte:02x}")
                    }
                }),
        ];
        prop::collection::vec(token, 1..=12)
            .prop_map(|parts| parts.concat())
            .prop_filter("non-dot segment", |s| s != "." && s != "..")
    }

    fn candidate_target() -> impl Strategy<Value = String> {
        let prefixes = &["/", "/", "/", "", "//", "http://h/"];
        (
            prop::collection::vec(segment(), 1..=6),
            prop::sample::select(prefixes),
            prop_oneof![3 => Just(""), 1 => Just("?a=%2F..&b")],
        )
            .prop_map(|(segments, prefix, query)| format!("{prefix}{}{query}", segments.join("/")))
    }

    proptest! {
        #![proptest_config(crate::property::config(2000))]

        #[test]
        fn accepted_paths_have_no_separator_dot_or_empty_segment_after_decoding(
            target in candidate_target(),
        ) {
            let Ok(uri) = Uri::from_str(&target) else {
                return Ok(());
            };
            if !valid_path(&uri) {
                return Ok(());
            }
            let path = uri
                .path()
                .strip_prefix('/')
                .expect("valid path starts with slash");
            for segment in path.split('/') {
                let decoded = percent_decode(segment);
                prop_assert!(!decoded.is_empty(), "{target:?}");
                prop_assert!(!decoded.contains(&b'/'), "{target:?}");
                prop_assert!(decoded != b"." && decoded != b"..", "{target:?}");
                // A second decode cannot produce one either.
                prop_assert!(!decoded.contains(&b'%'), "{target:?}");
            }
        }

        #[test]
        fn paths_built_from_allowed_segments_are_accepted(
            segments in prop::collection::vec(valid_segment(), 1..=6),
            query in prop_oneof![3 => Just(""), 1 => Just("?a=%2F..&b")],
        ) {
            let target = format!("/{}{query}", segments.join("/"));
            let uri = Uri::from_str(&target).expect("valid URI target");
            prop_assert!(valid_path(&uri), "{target:?}");
        }
    }

    fn accepts(target: &str) -> bool {
        // A target that does not parse never reaches the daemon either.
        Uri::from_str(target).is_ok_and(|uri| valid_path(&uri))
    }

    #[test]
    fn ordinary_api_paths_are_accepted() {
        for target in [
            "/server",
            "/sessions/0193a7b2-4c1d-7e8f-9a0b-1c2d3e4f5a6b/turns",
            "/files/src/main.rs",
            "/files/.config/albedo~1",
            "/sessions?limit=20&after=a%2Fb",
            "/files/my%20notes/caf%C3%A9",
            "/users/me@example.com:8080",
            "/files/a%2bb%40c%3Ad",
            "/frame/k3y/2/report%20%281%29%2C%20final%3B%5Bv2%5D.png",
        ] {
            assert!(accepts(target), "{target}");
        }
    }

    #[test]
    fn path_tricks_are_rejected() {
        for target in [
            // Not origin-form.
            "http://127.0.0.1:1/server",
            "https://evil.example/server",
            "127.0.0.1:1",
            "*",
            "server",
            // Empty segments, including the root and a trailing slash.
            "/",
            "//server",
            "/sessions//turns",
            "/sessions/",
            // Dot segments.
            "/.",
            "/..",
            "/sessions/../server",
            "/sessions/./turns",
            // Escapes that a later hop could turn into a separator, a dot
            // segment, or another escape.
            "/sessions%2F..%2Fserver",
            "/sessions%2f..%2fserver",
            "/%2e%2e/server",
            "/%2E/server",
            "/files/%252F",
            "/files/a%5Cb",
            "/files/a%3Fb",
            "/files/a%23b",
            "/files/a%00b",
            // Malformed escapes and raw characters outside the allowed set.
            "/files/a%",
            "/files/a%2",
            "/files/a%zz",
            "/files/a\\b",
            "/files/a;b",
            "/files/a,b",
        ] {
            assert!(!accepts(target), "{target}");
        }
    }

    #[test]
    fn only_listed_bytes_may_be_escaped() {
        for byte in 0..=u8::MAX {
            let printable = matches!(byte, b' '..=b'~' | 0x80..=0xff);
            let expected = printable && !b"./\\%?#".contains(&byte);
            for escape in [format!("%{byte:02X}"), format!("%{byte:02x}")] {
                assert_eq!(accepts(&format!("/files/a{escape}b")), expected, "{escape}");
            }
        }
    }
}
