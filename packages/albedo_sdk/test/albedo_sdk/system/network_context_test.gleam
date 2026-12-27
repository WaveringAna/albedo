//// A parallel map's workers are new processes, which start without the
//// caller's route. A provider request in one would leave the proxy the user
//// chose for that service, and no provider scenario can tell which process
//// opened a connection.

import albedo_http/route
import albedo_process/parallel
import albedo_sdk/network_context
import gleam/erlang/process

pub fn a_carried_route_reaches_every_parallel_worker_test() -> Nil {
  let proxy = route.Proxy(route.Socks5h, "127.0.0.1", 1080)
  let routes =
    network_context.with_route(proxy, fn() {
      parallel.map_carrying([1, 2, 3], 2, network_context.carried, fn(_) {
        // A map inside a worker runs its items in that worker.
        let inner =
          parallel.map_carrying([1, 2], 2, network_context.carried, fn(_) {
            Ok(network_context.current())
          })
        Ok(#(network_context.current(), inner))
      })
    })
  let inner = [Ok(proxy), Ok(proxy)]
  assert routes
    == [Ok(#(proxy, inner)), Ok(#(proxy, inner)), Ok(#(proxy, inner))]
  assert network_context.current() == route.Direct
}

pub fn spawn_and_spawn_unlinked_propagate_current_route_test() -> Nil {
  let proxy = route.Proxy(route.Socks5h, "127.0.0.1", 1080)
  let linked = process.new_subject()
  let unlinked = process.new_subject()
  network_context.with_route(proxy, fn() {
    let _ =
      network_context.spawn(fn() {
        process.send(linked, network_context.current())
      })
    let _ =
      network_context.spawn_unlinked(fn() {
        process.send(unlinked, network_context.current())
      })
    Nil
  })
  assert process.receive(linked, 1000) == Ok(proxy)
  assert process.receive(unlinked, 1000) == Ok(proxy)
  assert network_context.current() == route.Direct
}
