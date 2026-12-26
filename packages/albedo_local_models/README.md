# albedo_local_models

`albedo_local_models` gets the files of a small model that runs on this machine.
A caller pins a Hugging Face repository, a revision, and the size and SHA-256 of
each file. [`albedo-model`](../../native/model/README.md) runs the result.

[`albedo_local_models`](src/albedo_local_models.gleam) exports:

- `look` says which files are here and how many bytes are missing. It compares
  names and sizes only, so a client can call it to label a button.
- `ensure` returns a verified path for every file and downloads what is missing
  or damaged. It hashes every file on each call.
- `remove` deletes albedo's copy, finished or partial.
- `caches` lists the Hugging Face caches to read: the folder from a setting,
  `HF_HUB_CACHE`, `HUGGINGFACE_HUB_CACHE`, `HF_HOME`, `XDG_CACHE_HOME`, then
  `~/.cache/huggingface/hub`.

## Where files come from

`ensure` tries each file in this order and uses the first copy whose SHA-256
matches:

1. Albedo's folder, as `<owner>--<name>/<sha256>`.
2. Each Hugging Face cache, by the file's SHA-256 under `blobs/`, then by its
   path under the pinned revision in `snapshots/`.
3. A download into albedo's folder.

It never writes to a Hugging Face cache or deletes from one. Other tools can
clean that cache at any time, even after `ensure` returns. If the runner then
answers `model_missing`, call `ensure` again.

## Downloads

A download appends to `<sha256>.partial`. When a transfer breaks off, `ensure`
continues it at once as long as each attempt brings new bytes, then returns
`Interrupted`. The partial file stays, and the next call continues from it. To
cancel, kill the process that called `ensure`.

A file moves into place only after its SHA-256 matches. A mismatch deletes it
and returns `Mismatched`. After a successful download, `ensure` deletes files in
the model's folder that the pinned revision does not use.

`ensure` returns `DiskFull` before it downloads when the disk has less room than
the missing bytes. Redirects may only lead back to the same server or to Hugging
Face's hosts over HTTPS.

Calls for one repository take turns within the VM, so two callers share one
download. Another OS process with the same folder is not coordinated.

## Try it with the real model

This finds or downloads the 305 MB secrets model:

```sh
gleam run -m albedo_local_models/manual/secrets_model -- ~/albedo-models
```

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
