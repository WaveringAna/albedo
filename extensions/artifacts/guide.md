# Artifacts

An artifact is a versioned web page Albedo builds for you, such as a chart,
diagram, prototype, comparison, small tool, or built app. It opens beside the
chat in the web client, and as a browser link in the terminal client.

The `artifacts` extension is enabled by default. Every version is kept, and
artifacts outlive their originating session.

## Ask for one

Albedo makes an artifact unprompted when interactive output beats prose, or you
can ask for one directly:

> Put these three layouts side by side in an artifact.

> Chart this benchmark output so I can toggle machines and compare runs.

> Build a small tool where I paste an access log and see the slowest requests.

> Make an artifact tracking open issues on this repo and keep it open on the
> side.

![An artifact titled Build times: three tiles for the median, the slowest run and the number of runs, over a line chart of three machines across fourteen days.](artifact-chart.png)

![An artifact titled Slowest requests: a pasted access log on the left, and on the right its routes ranked by slowest time, the two over a second marked in red.](artifact-log.png)

Pages can load charting, mapping, and 3D libraries from CDNs.

## Iterate on an artifact

Ask for changes in the same chat and Albedo writes a new version of the same
artifact. Open artifact windows follow the newest version automatically.

![An artifact titled Three layouts for the settings page: three cards, each with a small wireframe, a short description and a button to pick it.](artifact-pick.png)

Artifacts can communicate with the chat:

- Clicking a button inside the page can call `albedo.send(text)` to post a
  message as you.
- `localStorage` state persists across reloads and versions, and Albedo can read
  that state and any page errors via `artifacts.state(id)` and
  `artifacts.errors(id)`.

## Live data

Artifact pages run in a sandbox with network access and no access to Albedo or
local files:

- **Self-fetching.** A page can poll public APIs or endpoints reachable from
  your browser.
- **Daemon updates.** For repository, database, or remote data, ask Albedo to
  update the artifact or put it on a
  [schedule](../../docs/agents-and-worktrees.md) such as
  `/schedule add every:3600 refresh the build-times artifact`.

## Open, find, and delete

Open and manage artifacts in either client:

- **Web client.** New artifacts open beside the chat, or inside it on a phone.
  Press `a` or run **artifact: open...** in the command palette to switch
  artifacts. Run **artifact: delete...** to permanently delete an artifact and
  all of its versions. Use the link and arrow buttons to copy the address or
  open the page in a new tab. Pin a version first to link to that version. A
  paired link needs a browser paired to the computer or its mesh. It does not
  grant access. Two artifact tabs per computer can open alongside the paired
  workspace.
- **Terminal client.** The transcript shows
  `↗ open artifact albedo made for you: <title>`. Open that link to view the
  artifact in your browser, and the tab reloads as new versions publish.

## Limits

A single file can be at most 16 MiB and a version at most 64 MiB. Directory
uploads skip `.git`, `node_modules`, `.DS_Store`, and `__pycache__`. Treat
artifact pages as untrusted agent-written code that has browser network access.

See the [Artifacts extension reference](README.md) for storage and serving
isolation details.
