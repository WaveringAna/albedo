//// the registry must stay free to answer the kernel during handoff

import albedo/assembly/composition/composition
import albedo/kernel as python
import albedo/kernel/link
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/runtime
import albedo_clock
import albedo_protect
import albedo_sdk/family
import albedo_sdk/letter
import albedo_sdk/storage
import albedo_sdk/store
import gleam/list
import gleam/option.{None, Some}
import gleam/result

pub fn adopt(
  host: runtime.Runtime,
  info: conversation.Info,
  parent: String,
  visit: String,
  task: String,
) -> Result(Nil, String) {
  let db = runtime.ledger(host)
  let adopted =
    albedo_protect.rescue(fn() {
      use _ <- result.try(attach(host, info, parent, visit))
      conversation.finish_handoff(
        db,
        letter.Letter(
          mail.new_id(),
          info.id,
          Some(parent),
          family.name_of(storage.host(db), parent),
          letter.Task,
          task,
          albedo_clock.system_ms(),
        ),
      )
    })
    |> result.replace_error("kernel handoff interrupted")
    |> result.flatten
  case adopted {
    Ok(Nil) -> Ok(Nil)
    Error(reason) -> {
      runtime.forget_session_async(host, info.id)
      use _ <- result.try(abort(db, info.id))
      Error(reason)
    }
  }
}

fn attach(
  host: runtime.Runtime,
  info: conversation.Info,
  parent: String,
  visit: String,
) -> Result(Nil, String) {
  let db = runtime.ledger(host)
  use prepared <- result.try(
    runtime.prepare_session(host, info.id, info.cwd)
    |> result.map_error(python.describe_error),
  )
  use instance <- result.try(python.promote_visit(
    db,
    info.id,
    parent,
    info.cwd,
    visit,
    composition.python_modules(prepared.composition),
  ))
  runtime.reattach_session(host, info.id, info.cwd)
  use observed <- result.try(runtime.observe_loaded(
    host,
    info.id,
    waiting: 5000,
  ))
  case observed.kernel {
    Some(python.Observation(
      instance_id: id,
      linked: True,
      stale: None,
      busy: False,
      ..,
    ))
      if id == instance
    -> Ok(Nil)
    _ -> Error("the transferred kernel did not become ready")
  }
}

// after a restart we can't tell if the parent got the reply. never run the task on a fresh kernel
pub fn recover(db: store.Store) -> Result(Nil, String) {
  use pending <- result.try(conversation.pending_handoffs(db))
  list.try_each(pending, abort(db, _))
}

fn abort(db: store.Store, id: String) -> Result(Nil, String) {
  use saved <- result.try(link.lookup(db, id))
  use _ <- result.try(case saved {
    None -> Ok(Nil)
    Some(record) -> link.bind(db, record).orphan()
  })
  conversation.abort_handoff(db, id)
}
