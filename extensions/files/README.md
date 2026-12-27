# albedo_ext_files

`albedo_ext_files` exposes bounded file reads, exact edits, directory listings,
workspace search, and uploaded media byte retrieval to Python. The `files`
extension is enabled by default, requires `["run"]`, and declares no
capabilities or tables.

- [`extension`](src/albedo_ext_files.gleam) exports `extension()`.
- [`extension.gleam`](src/albedo_ext_files/extension.gleam) registers the
  `files` module and the `files.image` host route.
- [`files.py`](../../python/bindings/execution/albedo_plugins/files.py)
  implements file operations and supervised searches inside the kernel's working
  directory.

## Read, edit, and uploaded media

- `files.read(path, start_line=1, end_line=None, limit=None, max_chars=16000)`
  returns numbered lines up to `max_chars` (hard cap 200,000), naming where to
  resume when truncated. `files.ls` lists one directory and excludes hidden
  files by default.
- `files.cat(path)` returns raw UTF-8 text up to 4 MiB without line numbers.
- `files.write` and remote file writes reject `read` listings (`refuse_listing`
  checks for rising line numbers on more than half of the lines). Use
  `Path.write_text` when writing numbered lines intentionally.
- `files.edit` performs exact unique replacements or atomic ordered edit lists
  on regular files up to 8 MiB. `_snapshot` and `_replace` detect concurrent
  edits before synced temp-file replacement, though another process can still
  race between comparison and `os.replace`.
- `await files.image(index=0, entry=None)` retrieves raw bytes for an uploaded
  image or audio or video clip. It checks the latest user message with uploads
  or the specified `entry` transcript sequence through
  [`conversation.uploaded_image`](../../apps/albedo/src/albedo/records/history/conversation.gleam).
  Unavailable or invalid lookups raise `FilesError` (`image_unavailable`) or
  `ValueError`.

## Search and credential boundary

- `await files.find` and `await files.paths` run ripgrep or a Python fallback as
  30-second supervised `run` jobs. When the kernel reads only the first page of
  search output, the kernel marks the rows as truncated. A ripgrep search that
  can read only some files returns partial results and marks them as truncated.
- `files.read`, `files.cat`, and `files.find` refuse and filter out the
  configured credentials file (`_refuse_secrets`). That check is an API guard,
  not an OS sandbox.

## Related pages

- [The detached kernel](../../robot-docs/kernel.md)
- [Kernel state and uploads](../../robot-docs/kernel-state.md)
- [Workspaces](../../robot-docs/workspaces.md)
- [All robot docs](../../robot-docs/README.md)
