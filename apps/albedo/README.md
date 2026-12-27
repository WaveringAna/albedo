# Albedo daemon

The Albedo daemon runs coding sessions, model turns, Python kernels, persistent
storage, and extension composition. These internal modules handle each area:

- [`albedo.main`](src/albedo.gleam) installs host resources and starts the
  daemon or dispatches storage CLI arguments.
- [`lifecycle/server`](src/albedo/lifecycle/server.gleam) exposes the daemon
  HTTP API, while [OpenAPI](../../docs/openapi.yaml) owns route and wire
  definitions.
- [`session`](src/albedo/session.gleam) defines the session protocol. Its
  [coordinator](src/albedo/session/actor/coordinator.gleam) runs the actor.
- [`runtime`](src/albedo/runtime) owns preparation and kernel lifetime.
- [`model_loop`](src/albedo/agent/model_loop) executes model and tool steps.
- [`composition/extensions`](src/albedo/assembly/composition/extensions.gleam)
  installs extension declarations and defaults using host contracts from the
  [SDK](../../packages/albedo_sdk/README.md).
- [`storage`](src/albedo/records/storage) owns core tables and migrations.

See [the runtime reference](../../robot-docs/runtime.md).
