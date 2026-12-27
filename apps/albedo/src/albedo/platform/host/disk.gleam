//// Daemon file system reads: directory listings and what a path names, for
//// maintenance sweeps that prune old files and for local folder browsing.

import albedo_file
import albedo_file/info as file_info
import gleam/erlang/atom
import gleam/result

pub type Kind {
  Regular
  Directory
  Other
}

/// What a path names, following symbolic links.
pub type Info {
  Info(kind: Kind, size: Int, modified_seconds: Int)
}

/// What a sweep needs to know about a regular file.
pub type RegularFile {
  RegularFile(size: Int, modified_seconds: Int)
}

/// The names in `directory`, or none when it cannot be listed.
pub fn list(directory: String) -> List(String) {
  case names(directory) {
    Ok(names) -> names
    Error(_) -> []
  }
}

/// The names in `directory`, or the POSIX reason it cannot be listed.
pub fn names(directory: String) -> Result(List(String), String) {
  file_info.list(directory)
  |> result.map_error(fn(error) { atom.to_string(file_info.reason(error)) })
}

/// The kind, size, and POSIX modification time of what `path` names. An
/// error is the POSIX reason, such as `enoent`, or `""` for any other.
pub fn info(path: String) -> Result(Info, String) {
  case file_info.read(path) {
    Error(error) -> Error(atom.to_string(file_info.reason(error)))
    Ok(found) -> Ok(Info(to_kind(found.kind), found.size, found.mtime))
  }
}

/// What a path names itself, without following a final symbolic link, with
/// the device and inode that identify a file under every name it has.
pub type LinkInfo {
  LinkInfo(
    kind: Kind,
    size: Int,
    modified_seconds: Int,
    device: Int,
    inode: Int,
  )
}

/// `info` for the path itself. A symbolic link is `Other`.
pub fn link_info(path: String) -> Result(LinkInfo, String) {
  case file_info.read_link(path) {
    Error(error) -> Error(atom.to_string(file_info.reason(error)))
    Ok(found) ->
      Ok(LinkInfo(
        to_kind(found.kind),
        found.size,
        found.mtime,
        found.major_device,
        found.inode,
      ))
  }
}

fn to_kind(kind: file_info.Kind) -> Kind {
  case kind {
    file_info.Regular -> Regular
    file_info.Directory -> Directory
    file_info.Symlink | file_info.Device | file_info.Other -> Other
  }
}

/// The size and POSIX modification time of a regular file. Anything else,
/// including a missing path, is `Error(Nil)`.
pub fn regular_file(path: String) -> Result(RegularFile, Nil) {
  case info(path) {
    Ok(Info(Regular, size, modified)) -> Ok(RegularFile(size, modified))
    _ -> Error(Nil)
  }
}

/// Delete a file. Answers whether it was deleted.
pub fn delete(path: String) -> Bool {
  result.is_ok(albedo_file.remove(path))
}

/// Remove `directory` when it is empty.
pub fn remove_empty_directory(directory: String) -> Nil {
  let _removed = albedo_file.delete_directory(directory)
  Nil
}

pub fn join(directory: String, name: String) -> String {
  albedo_file.join(directory, name)
}
