//// Vectors stay behind when a session moves. The daemon that receives it may
//// embed with another model, and makes its own when the session is asked about.

import albedo_sdk/transfer.{Excluded}

pub fn adapter() -> transfer.Adapter {
  transfer.declare("ask", [], [
    Excluded("ask_sessions", "How far this daemon's embedding model has come."),
    Excluded("ask_vectors", "Made by this daemon's embedding model."),
    Excluded("ask_places", "Where this daemon's vectors belong."),
    Excluded("ask_dropped", "What this daemon still has to delete."),
  ])
}
