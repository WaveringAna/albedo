//// How a cell ended, as the kernel's done frame names it.
////
//// Cells are journaled with their status as the constructor's Erlang atom,
//// so renaming a constructor changes the stored format.

pub type CellStatus {
  Succeeded
  Failed
  Interrupted
  Backgrounded
}

/// The wire name of a cell result's status.
pub fn wire_name(status: CellStatus) -> String {
  case status {
    Succeeded -> "ok"
    Failed -> "error"
    Interrupted -> "interrupted"
    Backgrounded -> "backgrounded"
  }
}

pub fn parse_wire(name: String) -> Result(CellStatus, Nil) {
  case name {
    "ok" -> Ok(Succeeded)
    "error" -> Ok(Failed)
    "interrupted" -> Ok(Interrupted)
    "backgrounded" -> Ok(Backgrounded)
    _ -> Error(Nil)
  }
}
