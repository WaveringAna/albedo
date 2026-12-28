import albedo_sdk/transfer

pub fn adapter() -> transfer.Adapter {
  transfer.declare("worktrees", [], [
    transfer.Excluded(
      "worktrees",
      "worktree checkouts live under this daemon's home",
    ),
    transfer.Excluded(
      "agent_worktree_caches",
      "device and inode identify a checkout on the source daemon's filesystem",
    ),
  ])
}
