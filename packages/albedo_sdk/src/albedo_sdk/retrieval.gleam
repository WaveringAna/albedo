//// What a model provider can do with text besides chat, for finding things in
//// it: `attend` scores lines against a question, and `embed` turns texts into
//// vectors. `extension.ModelProvider` says which of them a provider does, and
//// `extension.attenders` and `extension.embedders` list the saved profiles
//// that can.

/// Lines and what to look for in them.
pub type Question {
  Question(
    text: String,
    /// Where the lines came from, such as a path.
    source: String,
    lines: List(String),
  )
}

/// What a text is embedded as. Some models embed the two differently, and a
/// vector of one role is only comparable with vectors of the other.
pub type Role {
  Query
  Document
}

/// Scores of the lines asked about, one each and in order. Higher answers the
/// question better, and only scores of one answer compare.
pub type Scores =
  List(Float)

/// A text as numbers. Only vectors of one model compare.
pub type Vector =
  List(Float)

/// A saved profile that scores lines.
pub type Attender {
  Attender(profile: String, attend: fn(Question) -> Result(Scores, String))
}

/// A saved profile that embeds texts with the model asked for. The answer
/// holds one vector per text, in order.
pub type Embedder {
  Embedder(
    profile: String,
    embed: fn(String, Role, List(String)) -> Result(List(Vector), String),
  )
}
