//// The workers an MCP client's HTTP POSTs run in: one for each request, by
//// its id, and those that carry no request. `albedo_ext_mcp/client` starts
//// them and hears how each one ends.

import albedo_process
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/option.{type Option, None, Some}

pub opaque type Posts {
  Posts(requests: Dict(Int, Pid), anonymous: List(Pid))
}

/// No workers.
pub fn new() -> Posts {
  Posts(dict.new(), [])
}

/// `posts` with `worker` posting request `id`, or a message with no id.
pub fn add(posts: Posts, id: Option(Int), worker: Pid) -> Posts {
  case id {
    Some(id) ->
      Posts(..posts, requests: dict.insert(posts.requests, id, worker))
    None -> Posts(..posts, anonymous: [worker, ..posts.anonymous])
  }
}

/// `posts` without `worker`, whose POST of request `id`, or of a message with
/// no id, ended.
pub fn retire(posts: Posts, worker: Pid, id: Option(Int)) -> Posts {
  case id {
    Some(id) -> Posts(..posts, requests: dict.delete(posts.requests, id))
    None ->
      Posts(
        ..posts,
        anonymous: list.filter(posts.anonymous, fn(active) { active != worker }),
      )
  }
}

/// `posts` without the worker still waiting on request `id`, which is
/// stopped.
pub fn abandon(posts: Posts, id: Int) -> Posts {
  case dict.get(posts.requests, id) {
    Ok(worker) -> {
      stop(worker)
      Posts(..posts, requests: dict.delete(posts.requests, id))
    }
    Error(Nil) -> posts
  }
}

/// Stops every worker.
pub fn stop_all(posts: Posts) -> Nil {
  dict.each(posts.requests, fn(_, worker) { stop(worker) })
  list.each(posts.anonymous, stop)
}

/// Stops a linked worker without ending the client with it.
fn stop(worker: Pid) -> Nil {
  albedo_process.unlink_and_kill(worker)
}
