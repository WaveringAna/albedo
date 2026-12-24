import albedo_ext_ask/wire
import gleam/bit_array
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn an_answer_scores_every_line_or_is_refused_test() -> Nil {
  let body =
    bit_array.from_string("{\"answers\":{\"line\":{\"scores\":[0.5,1]}}}")
  assert wire.scores(200, body, 2) == Ok([0.5, 1.0])
  assert wire.scores(200, body, 3)
    == Error("the ask endpoint scored another number of lines")
  assert wire.scores(429, <<"slow down">>, 2)
    == Error("the ask endpoint answered HTTP 429: slow down")
}
