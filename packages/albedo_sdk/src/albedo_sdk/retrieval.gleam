//// What a model provider can do with text besides chat, for finding things in
//// it: `attend` scores lines against a question, and `embed` turns texts into
//// vectors. `extension.ModelProvider` says which of them a provider does, and
//// `extension.finders` lists the saved profiles that can.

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

/// Texts to embed as one role, with vectors of `numbers` numbers from a model
/// that can shorten them. Another answers its own size.
pub type Texts {
  Texts(role: Role, numbers: Int, texts: List(String))
}

/// Scores of the lines asked about, one each and in order. Higher answers the
/// question better, and only scores of one answer compare.
pub type Scores =
  List(Float)

/// A text as numbers. Only vectors of one model compare.
pub type Vector =
  List(Float)

/// The saved profiles that can do either, by name.
pub type Finders {
  Finders(attenders: List(Attender), embedders: List(Embedder))
}

/// A saved profile that scores lines.
pub type Attender {
  Attender(profile: String, attend: fn(Question) -> Result(Scores, String))
}

/// A saved profile that embeds texts with the model asked for. The answer
/// holds one vector per text, in order.
pub type Embedder {
  Embedder(
    profile: String,
    embed: fn(String, Texts) -> Result(List(Vector), String),
  )
}
