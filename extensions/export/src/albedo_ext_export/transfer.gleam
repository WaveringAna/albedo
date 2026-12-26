//// Exports stay on the daemon that made them: their files are on its disk,
//// and a moved session can be exported again where it is.

import albedo_sdk/transfer

pub fn adapter() -> transfer.Adapter {
  transfer.declare("export", [], [
    transfer.Excluded(
      "export_jobs",
      "an export's files are on the machine that made it",
    ),
    transfer.Excluded(
      "export_findings",
      "marks in the copy an export keeps on the machine that made it",
    ),
  ])
}
