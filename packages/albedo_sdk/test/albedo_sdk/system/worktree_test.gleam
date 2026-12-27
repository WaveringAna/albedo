import albedo_sdk/worktree

pub fn joining_paths_preserves_spaces_in_directory_names_test() -> Nil {
  assert worktree.join_path("/a ", "b") == "/a /b"
  assert worktree.join_path("/", " b") == "/ b"
}
