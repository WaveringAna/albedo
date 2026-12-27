//// The session's durable namespace and accompanying files.

import albedo/platform/host/disk
import albedo_file
import gleam/bool
import gleam/option.{type Option, None, Some}
import gleam/string

pub fn path(home: String, session: String) -> Option(String) {
  use <- bool.guard(
    when: session == ""
      || string.contains(session, "/")
      || string.contains(session, ".."),
    return: None,
  )
  Some(home <> "/kernels/" <> session <> ".state")
}

pub fn originals(path: String) -> String {
  path <> ".originals"
}

pub fn discard_sidecars(path: String) -> Nil {
  let _deleted_jobs = disk.delete(path <> ".jobs.json")
  let _deleted_originals = albedo_file.delete_tree(originals(path))
  Nil
}
