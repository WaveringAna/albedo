//// How a step of an export ended without a result.

import albedo_ext_export/ledger

pub type Stop {
  Failed(ledger.Failure)
  Cancelled
}
