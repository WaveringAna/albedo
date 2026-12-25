//// The passages of a session's transcript nearest in meaning to a question.

import albedo_ext_ask/embeddings
import albedo_ext_ask/filler.{type Filler}
import albedo_ext_ask/vector
import albedo_ext_ask/vectors
import albedo_process/within
import albedo_sdk/retrieval
import albedo_sdk/storage
import gleam/option.{None, Some}
import gleam/result

/// A question waits this long for its vector before it is answered by words.
const embed_ms = 500

/// How many passages to find. More found no more answers when ranked with those
/// that match by words.
const count = 100

/// Best first, each by its row and its first line, among the rows that have
/// vectors so far. Rows that have none yet get them for the next question.
/// Empty when nothing is chosen to embed with.
pub fn find(
  storage: storage.Storage,
  session: String,
  finders: fn() -> Result(retrieval.Finders, String),
  filler: Filler,
  question: String,
) -> Result(List(#(Int, Int)), String) {
  use pick <- result.try(embeddings.picked())
  case pick {
    None -> Ok([])
    Some(model) -> {
      filler.asked(filler, session, finders)
      use finders <- result.try(finders())
      use embed <- result.try(embeddings.embedder(finders.embedders, model))
      use progress <- result.try(vectors.progress(storage, session, model))
      case progress {
        None -> Ok([])
        Some(progress) -> {
          use target <- result.try(target(embed, question))
          vectors.nearest(storage, progress, target, count)
        }
      }
    }
  }
}

fn target(
  embed: embeddings.Embed,
  question: String,
) -> Result(vector.Target, String) {
  let texts = retrieval.Texts(retrieval.Query, vector.numbers, [question])
  case within.run(embed_ms, fn() { embed(texts) }) {
    Ok(Ok([numbers])) -> Ok(vector.target(numbers))
    Ok(Ok(_)) -> Error("the endpoint did not send one embedding")
    Ok(Error(reason)) -> Error(reason)
    Error(Nil) -> Error("the embedding model took over half a second")
  }
}
