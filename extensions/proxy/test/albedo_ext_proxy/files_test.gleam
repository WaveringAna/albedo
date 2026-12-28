//// An upload as the proxy reads it from a multipart body. The defects: the
//// `file` part's bytes cut, extended or mixed with another part's, its
//// filename or type lost, or a part before it taken for the file.

import albedo_ext_proxy/files
import albedo_property
import gleam/bit_array
import gleam/list
import qcheck

pub fn the_file_part_reads_back_whole_test() -> Nil {
  use #(bytes, before, name, quoted) <- albedo_property.run(
    300,
    qcheck.tuple4(
      qcheck.byte_aligned_bit_array(),
      qcheck.bool(),
      qcheck.non_empty_string_from(qcheck.lowercase_ascii_codepoint()),
      qcheck.bool(),
    ),
  )
  // The delimiter prefix can occur in binary data without ending the part.
  let boundary = "albedo-boundary-7f3a"
  let bytes =
    bit_array.concat([
      <<"\r\n--":utf8, boundary:utf8, "x":utf8>>,
      bytes,
      <<"--\r\n":utf8>>,
    ])
  let name = case quoted {
    True -> name <> ";part"
    False -> name
  }
  let part = fn(field, filename, mime, content) {
    bit_array.concat([
      <<"--":utf8, boundary:utf8, "\r\n":utf8>>,
      <<"Content-Disposition: form-data; name=\"":utf8, field:utf8, "\"":utf8>>,
      <<filename:utf8, "\r\nContent-Type: ":utf8, mime:utf8, "\r\n\r\n":utf8>>,
      content,
      <<"\r\n":utf8>>,
    ])
  }
  let filename = case quoted {
    True -> "; filename=\"" <> name <> ".png\""
    False -> "; filename=" <> name <> ".png"
  }
  let body =
    bit_array.concat(
      list.flatten([
        case before {
          True -> [part("purpose", "", "text/plain", <<"user_data":utf8>>)]
          False -> []
        },
        [part("file", filename, "image/png", bytes)],
        [<<"--":utf8, boundary:utf8, "--\r\n":utf8>>],
      ]),
    )
  let content_type = "multipart/form-data; boundary=\"" <> boundary <> "\""
  assert files.upload(content_type, body)
    == Ok(files.Upload(name <> ".png", "image/png", bytes))
  assert files.upload("application/json", body) |> is_error
}

fn is_error(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> False
    Error(_) -> True
  }
}
