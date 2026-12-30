//// Saved cells and durable kernel outcomes move with a session. Live kernel
//// links and stages are excluded and stay on this daemon.
////
//// The adapter is core's, listed by `transfer/transfer.adapters` after the core
//// adapter. Its owner name stays `python` and its table versions stay as the
//// python extension declared them, because both are on the wire: a peer of any
//// version stages and checks these segments under that owner.

import albedo/generated/sql/kernel/transfer_sql
import albedo_sdk/transfer.{Excluded, Table}

/// The images the cells' outcomes name move with the export's own image
/// collection, which core runs, since the kernel journal is core's.
/// Outbox frames and call replies are exported for diagnostics and staged
/// only; the target never resends or replays them. Their `seq` and
/// `reply_seq` count frames of one kernel. Only a shared output follows
/// the transcript to its new sequence number.
pub fn adapter() -> transfer.Adapter {
  let adapter =
    transfer.declare(
      "python",
      [
        Table("cells", 1, transfer.session_scope),
        Table("cell_traces", 1, transfer_sql.cell_scope),
        Table("kernel_outbox", 1, transfer.session_scope),
        Table("kernel_calls", 1, transfer_sql.scoped_kernels_scope),
        Table("kernel_lost", 1, transfer.session_scope),
      ],
      [
        Excluded(
          "cell_host_media",
          "media waiting for a cell on the source daemon",
        ),
        Excluded("kernel_links", "live kernel pid, token and run directory"),
        Excluded("kernel_stages", "a kernel booting on the source host"),
        Excluded("kernel_orphans", "source-host processes awaiting reaping"),
      ],
    )
  transfer.Adapter(..adapter, shifts: [
    transfer.Shift("cells", "output_seq", transfer.Transcript),
  ])
}
