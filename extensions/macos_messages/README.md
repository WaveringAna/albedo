# macOS Messages (`albedo_ext_macos_messages`)

`"macos-messages"`
([`albedo_ext_macos_messages.gleam`](src/albedo_ext_macos_messages.gleam), off
by default) is a macOS-scoped extension that lets a session read local Apple
Messages history from `~/Library/Messages/chat.db` and send messages as the
signed-in macOS user through `Messages.app`. See the
[macOS Messages user guide](guide.md) and [Photon iMessage](../photon/README.md)
for the separate cloud-paired bot line.

- **Platform**: `platform.MacOS` via `extension.PlatformPlugin` (omitted during
  installation on non-macOS hosts rather than quarantined)
- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `PlatformPlugin([platform.MacOS])`, `SettingsPlugin`,
  `StartupPlugin` (`StartedTool`)

## Settings and scope policy

[`config.gleam`](src/albedo_ext_macos_messages/config.gleam) declares the
`macos-messages` section of `extensions.json` with a live read-only `status` row
and explicit, fail-closed scopes:

- `readScope`: `"allowlist"` (default), `"direct"` (all 1:1 chats plus group
  chats explicitly listed in `allowRead`), or `"all"` (all 1:1 and group chats)
- `sendScope`: `"disabled"` (default), `"allowlist"`, `"direct"` (any 1:1
  contact or 1:1 chat), or `"all"` (1:1 contacts and existing group chats)
- `allowRead` and `allowSend`: maps from friendly alias to phone number (or 5–6
  digit SMS short code), email address, full chat GUID (`any;-;...`,
  `any;+;...`, `iMessage;-;...`, or `iMessage;+;...`), or group chat identifier
  (`chat<digits>` or 32-character hex ID)
- `maxMessages`: `1..200`, default `50`
- `maxSendsPerHour`: `1..200`, default `20`
- `databasePath`: optional path overriding `~/Library/Messages/chat.db`
- `addressBookPath`: optional path overriding
  `~/Library/Application Support/AddressBook` (for contact name resolution)

[`target.gleam`](src/albedo_ext_macos_messages/target.gleam) normalizes phone
numbers and lowercases emails for matching. A direct handle in `allowRead` or
`allowSend` matches only 1:1 chats (`!is_group`) and never authorizes a group
chat containing that contact. Sending to a group chat requires its full chat
GUID.

## Helper bridge and send guard

[`bridge.gleam`](src/albedo_ext_macos_messages/bridge.gleam) runs the one-shot
Python helper
[`albedo_macos_messages.py`](../../python/runtime/process/albedo_macos_messages.py)
through [`sdk/helper`](../../packages/albedo_sdk/src/albedo_sdk/helper.gleam)
with a 15-second timeout and cancellation cleanup via
[`albedo_helper_lifetime.py`](../../python/runtime/process/albedo_helper_lifetime.py).

[`bridge.openapi.yaml`](bridge.openapi.yaml) describes the helper's requests and
replies and the results returned to the kernel. The bridge ignores unmodeled
helper fields and supplies the existing defaults before encoding a kernel
result. Run `./generate.sh` inside `nix develop` after changing the schema. Add
`--check` to compare the schema with the checked-in codecs.

- **Read-only database access**: the helper opens `chat.db` with SQLite URI
  `?mode=ro` and sets `PRAGMA query_only = ON`. It decodes `message.text` and
  Apple's `typedstream` `message.attributedBody` blobs, converts CoreData
  timestamps (nanoseconds or seconds since 2001-01-01 UTC) to RFC3339, and
  returns Tapback reactions, thread reply references, and attachment metadata
  (basename, MIME type, byte size). It also reads local Apple Contacts
  (`~/Library/Application Support/AddressBook/**/AddressBook-v22.abcddb`,
  covered by Full Disk Access) strictly read-only to populate chat
  `display_name`, `participant_names`, message `sender_name`, name-based chat
  search, and scoped `contacts()` lookup.
- **Defense in depth**: `bridge.gleam` re-checks every returned chat and search
  hit against `config.chat_readable` before returning JSON to the kernel.
- **Argv-only AppleScript sending**: outbound sends invoke `/usr/bin/osascript`
  with static AppleScript source (`on run argv`) and pass the target, text, and
  optional service after `--`. Untrusted text is never interpolated into
  AppleScript source.
- **Rate limiting and idempotency**:
  [`guard.gleam`](src/albedo_ext_macos_messages/guard.gleam) runs one unnamed
  OTP actor stopped on `storage.stop_before_close`. It enforces the rolling
  1-hour `maxSendsPerHour` cap and caches up to 512 per-session `(session, key)`
  send receipts. Identical retries return the cached receipt without re-sending,
  conflicting reuse of a key is refused, definite pre-send failures release the
  rate slot, and uncertain failures (such as a send timeout) retain the slot and
  block blind retries under the same key.

## Kernel binding

[`macos_messages.py`](../../python/bindings/services/albedo_plugins/macos_messages.py)
exposes `messages` and `MessagesError` to the Python kernel through the
`macos_messages` route in
[`rpc.gleam`](src/albedo_ext_macos_messages/rpc.gleam):

- `await messages.status()`
- `await messages.contacts(query=None, limit=20)`
- `await messages.chats(limit=20, query=None)`
- `await messages.read(chat, limit=20, before=None, after=None)`
- `await messages.search(query, chat=None, limit=20)`
- `await messages.send(to, text, service=None, key=None)`

The module declares `PLATFORMS = ("darwin",)` so
[`api_docs_test.py`](../../e2e/scenarios/extensions/api_docs_test.py) checks it
on macOS and skips it on Linux.

## Related pages

- [macOS Messages user guide](guide.md)
- [Plugins](../../robot-docs/plugins.md)
- [Photon iMessage](../photon/README.md)
- [All robot docs](../../robot-docs/README.md)
