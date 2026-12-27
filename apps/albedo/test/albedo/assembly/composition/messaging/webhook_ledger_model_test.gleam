//// The webhook ledger against a model (extensions/webhooks/README.md, "Delivery").
////
//// Defects: a delivery stored for a bad or stale signature, an oversized
//// body, or a disabled or deleted hook; a repeated event id stored twice,
//// or a repeated id with another body accepted; a delivery stored without
//// its letter; pending and delivered receipt pages that miss, repeat, or
//// misfile a delivery. Generated histories over two hooks on two sessions
//// accept deliveries (valid, mutated, missing or stale signatures; small
//// bodies from a pool and one over 64 KiB; event ids from a pool of three
//// or none), rotate secrets, disable, enable, and delete hooks, and mark
//// letters delivered. After each step the stored deliveries and both
//// receipt pages of each live hook must equal the model. A full inbox is
//// `webhooks_test.full_inbox_refuses_new_delivery_test`.

import albedo/assembly/composition/sdk_c_support
import albedo/records/storage/inbox
import albedo/records/transfer/transfers
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_webhooks/extension as webhooks_ext
import albedo_ext_webhooks/ledger as webhooks
import albedo_property
import albedo_sdk/credentials
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/settings_documents
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/bit_array
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qcheck.{type Generator}
import sqlight

fn sign(body: BitArray, secret: String) -> String {
  let mac = crypto.hmac(body, crypto.Sha256, bit_array.from_string(secret))
  "sha256=" <> string.lowercase(bit_array.base16_encode(mac))
}

type Signature {
  Valid
  Mutated
  Missing
  /// Signed with the secret before the last rotation.
  Stale
}

type Op {
  Accept(hook: Int, key: Option(String), body: Int, signature: Signature)
  Rotate(hook: Int)
  Enable(hook: Int, enabled: Bool)
  Select(hook: Int, enabled: Bool)
  Delete(hook: Int)
  /// The session reads the letter of the `n`th stored delivery.
  Read(n: Int)
}

type Stored {
  Stored(hook: Int, id: String, key: Option(String), body: Int, read: Bool)
}

type Hook {
  Hook(
    id: String,
    session: String,
    secret: String,
    old: String,
    enabled: Bool,
    selected: Bool,
    live: Bool,
  )
}

type Model {
  Model(hooks: Dict(Int, Hook), stored: List(Stored))
}

fn body(n: Int) -> BitArray {
  case n {
    3 -> <<0:size({ 65_537 * 8 })>>
    n -> <<"{\"event\":":utf8, { string.inspect(n) }:utf8, "}":utf8>>
  }
}

fn ops() -> List(#(Int, Generator(Op))) {
  let hook = qcheck.bounded_int(0, 1)
  let key =
    qcheck.from_weighted_generators(#(1, qcheck.return(None)), [
      #(
        3,
        qcheck.map(qcheck.bounded_int(1, 3), fn(n) {
          Some("event-" <> string.inspect(n))
        }),
      ),
    ])
  let signature =
    qcheck.from_weighted_generators(#(6, qcheck.return(Valid)), [
      #(1, qcheck.return(Mutated)),
      #(1, qcheck.return(Missing)),
      #(1, qcheck.return(Stale)),
    ])
  [
    #(8, {
      use #(hook, key) <- qcheck.bind(qcheck.tuple2(hook, key))
      use #(body, signature) <- qcheck.map(qcheck.tuple2(
        qcheck.from_weighted_generators(#(6, qcheck.bounded_int(0, 2)), [
          #(1, qcheck.return(3)),
        ]),
        signature,
      ))
      Accept(hook, key, body, signature)
    }),
    #(1, qcheck.map(hook, Rotate)),
    #(2, qcheck.map2(hook, qcheck.bool(), Enable)),
    #(2, qcheck.map2(hook, qcheck.bool(), Select)),
    #(1, qcheck.map(hook, Delete)),
    #(3, qcheck.map(qcheck.bounded_int(0, 9), Read)),
  ]
}

fn database() -> storage.Storage {
  let assert Ok(db) =
    store_fixture.start_with_schema(
      ":memory:",
      "PRAGMA foreign_keys=ON; CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); INSERT INTO sessions(id) VALUES('infra'),('other');",
      core_store.tables(),
    )
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(Nil) =
    store.writing(db, fn(connection) {
      use _ <- result.try(extension_sql.create_session_extensions(connection))
      albedo_sqlite.run(
        "INSERT INTO session_extensions(session,name,enabled) VALUES('infra','webhooks',1),('other','webhooks',1)",
        on: connection,
        with: [],
      )
    })
  let db =
    storage.declare(
      storage.new(db, "webhooks", webhooks.tables),
      webhooks_ext.uses,
    )
  let assert Ok(Nil) = webhooks.initialise(db, inbox.extension_inbox())
  db
}

fn start(db: storage.Storage, home: String) -> Model {
  let hooks =
    [#(0, "infra"), #(1, "other")]
    |> list.map(fn(entry) {
      let assert Ok(webhooks.Provisioned(hook, secret)) =
        webhooks.create_at(db, home, webhooks.Human, entry.1, "alerts", None)
      #(entry.0, Hook(hook.id, entry.1, secret, secret, True, True, True))
    })
  Model(dict.from_list(hooks), [])
}

fn hook(model: Model, n: Int) -> Hook {
  let assert Ok(found) = dict.get(model.hooks, n)
  found
}

fn revision(db: storage.Storage, id: String) -> Int {
  let assert Ok(found) = webhooks.find(db, id)
  found.revision
}

fn apply(db: storage.Storage, home: String, model: Model, op: Op) -> Model {
  case op {
    Accept(n, key, b, signature) ->
      accept_step(db, home, model, n, key, b, signature)
    Rotate(n) -> rotate_step(db, home, model, n)
    Enable(n, enabled) -> enable_step(db, model, n, enabled)
    Select(n, enabled) -> select_step(db, model, n, enabled)
    Delete(n) -> delete_step(db, home, model, n)
    Read(k) -> read_step(db, model, k)
  }
}

fn is_signed(signature: Signature, target: Hook) -> Bool {
  signature == Valid || { signature == Stale && target.old == target.secret }
}

fn accept_step(
  db: storage.Storage,
  home: String,
  model: Model,
  n: Int,
  key: Option(String),
  b: Int,
  signature: Signature,
) -> Model {
  let target = hook(model, n)
  let bytes = body(b)
  let headers = signature_headers(signature, bytes, target)
  let got =
    webhooks.accept_at(
      db,
      inbox.extension_inbox(),
      home,
      target.id,
      headers,
      bytes,
      key,
    )
  let active = target.live && target.enabled
  let signed = is_signed(signature, target)
  case b == 3, active, signed, target.selected {
    True, _, _, _ -> {
      let assert Error(webhooks.Invalid(_)) = got
      model
    }
    _, False, _, _ -> {
      assert got == Error(webhooks.NotFound)
      model
    }
    _, _, False, _ -> {
      assert got == Error(webhooks.Unauthorized)
      model
    }
    _, _, _, False -> {
      assert got == Error(webhooks.NotFound)
      model
    }
    False, True, True, True -> accept_earlier(model, n, key, b, got)
  }
}

fn accept_earlier(
  model: Model,
  n: Int,
  key: Option(String),
  b: Int,
  got: Result(String, webhooks.Error),
) -> Model {
  case prior_receipt(model, n, key) {
    Ok(previous) if previous.body == b -> {
      assert got == Ok(previous.id)
      model
    }
    Ok(_) -> {
      assert got == Error(webhooks.Conflict)
      model
    }
    Error(Nil) -> {
      let assert Ok(id) = got
      assert !list.any(model.stored, fn(s) { s.id == id })
      Model(
        ..model,
        stored: list.append(model.stored, [Stored(n, id, key, b, False)]),
      )
    }
  }
}

fn rotate_step(
  db: storage.Storage,
  home: String,
  model: Model,
  n: Int,
) -> Model {
  let target = hook(model, n)
  case target.live {
    False -> model
    True -> {
      let assert Ok(webhooks.Provisioned(_, secret)) =
        webhooks.rotate_at(
          db,
          home,
          webhooks.Human,
          target.session,
          target.id,
          revision(db, target.id),
          None,
        )
      set(model, n, Hook(..target, old: target.secret, secret: secret))
    }
  }
}

fn enable_step(
  db: storage.Storage,
  model: Model,
  n: Int,
  enabled: Bool,
) -> Model {
  let target = hook(model, n)
  case target.live {
    False -> model
    True -> {
      let assert Ok(_) =
        webhooks.set_enabled(
          db,
          webhooks.Human,
          target.session,
          target.id,
          revision(db, target.id),
          enabled,
        )
      set(model, n, Hook(..target, enabled:))
    }
  }
}

fn select_step(
  db: storage.Storage,
  model: Model,
  n: Int,
  enabled: Bool,
) -> Model {
  let target = hook(model, n)
  let flag = case enabled {
    True -> 1
    False -> 0
  }
  let assert Ok(_) =
    storage.query(db, fn(connection) {
      albedo_sqlite.run(
        "INSERT INTO session_extensions(session,name,enabled) VALUES(?,'webhooks',?) ON CONFLICT(session,name) DO UPDATE SET enabled=excluded.enabled",
        on: connection,
        with: [sqlight.text(target.session), sqlight.int(flag)],
      )
    })
  set(model, n, Hook(..target, selected: enabled))
}

fn delete_step(
  db: storage.Storage,
  home: String,
  model: Model,
  n: Int,
) -> Model {
  let target = hook(model, n)
  case target.live {
    False -> model
    True -> {
      let assert Ok(_) =
        webhooks.delete_at(
          db,
          home,
          webhooks.Human,
          target.session,
          target.id,
          revision(db, target.id),
        )
      let model = set(model, n, Hook(..target, live: False))
      Model(..model, stored: list.filter(model.stored, fn(s) { s.hook != n }))
    }
  }
}

fn read_step(db: storage.Storage, model: Model, k: Int) -> Model {
  case list.drop(model.stored, k) {
    [] -> model
    [chosen, ..] -> {
      let assert Ok(_) =
        storage.query(db, fn(connection) {
          sqlight.query(
            "UPDATE mail SET delivered_at=1 WHERE id=? AND delivered_at IS NULL",
            connection,
            [sqlight.text(chosen.id)],
            decode.dynamic,
          )
        })
      Model(
        ..model,
        stored: list.map(model.stored, fn(s) {
          case s.id == chosen.id {
            True -> Stored(..s, read: True)
            False -> s
          }
        }),
      )
    }
  }
}

fn signature_headers(
  signature: Signature,
  bytes: BitArray,
  target: Hook,
) -> List(#(String, String)) {
  case signature {
    Valid -> [#("x-albedo-signature", sign(bytes, target.secret))]
    Stale -> [#("x-albedo-signature", sign(bytes, target.old))]
    Mutated -> [
      #("x-albedo-signature", sign(<<bytes:bits, 1>>, target.secret)),
    ]
    Missing -> []
  }
}

fn prior_receipt(
  model: Model,
  n: Int,
  key: Option(String),
) -> Result(Stored, Nil) {
  list.find(model.stored, fn(s) { s.hook == n && key != None && s.key == key })
}

fn set(model: Model, n: Int, hook: Hook) -> Model {
  Model(..model, hooks: dict.insert(model.hooks, n, hook))
}

fn ids(
  receipts: Result(List(webhooks.Receipt), webhooks.Error),
) -> List(String) {
  let assert Ok(found) = receipts
  list.map(found, fn(receipt) { receipt.id }) |> list.sort(string.compare)
}

fn letters(db: storage.Storage) -> List(String) {
  let assert Ok(found) =
    storage.query(db, fn(connection) {
      sqlight.query(
        "SELECT id FROM mail ORDER BY id",
        connection,
        [],
        decode.field(0, decode.string, decode.success),
      )
    })
  found
}

fn check(db: storage.Storage, home: String, model: Model) -> Nil {
  let assert Ok(creds) = settings_documents.read(home, "creds.json")
  let assert Ok(secrets) = settings_documents.object(creds, "webhooks")
  dict.each(model.hooks, fn(n, target) {
    case target.live {
      False -> {
        assert !dict.has_key(secrets, target.id)
      }
      True -> {
        // The column selects the hook's one staged key, and never holds the
        // key itself.
        let assert Ok([#(column, marker)]) =
          storage.snapshot(db, fn(connection) {
            albedo_sqlite.rows(
              "SELECT secret, secret_ref FROM webhook_hooks WHERE id=?",
              on: connection,
              with: [sqlight.text(target.id)],
              expecting: {
                use column <- decode.field(0, decode.string)
                use marker <- decode.field(1, decode.optional(decode.string))
                decode.success(#(column, marker))
              },
            )
          })
        assert column != target.secret
        assert credentials.resolve(
            credentials.staged(home, "webhooks"),
            target.id,
            credentials.SecretColumn(column, marker),
          )
          == Ok(target.secret)
        let assert Ok(row) = dict.get(secrets, target.id)
        assert decode.run(row, decode.dict(decode.string, decode.dynamic))
          |> result.map(dict.size)
          == Ok(1)
        check_receipts(db, model, n, target)
      }
    }
  })
  // Each stored delivery has its letter, posted under its id.
  let posted = letters(db)
  list.each(model.stored, fn(s) {
    assert list.contains(posted, s.id)
  })
}

fn check_receipts(
  db: storage.Storage,
  model: Model,
  n: Int,
  target: Hook,
) -> Nil {
  let mine = list.filter(model.stored, fn(s) { s.hook == n })
  let want = fn(read) {
    mine
    |> list.filter(fn(s) { s.read == read })
    |> list.map(fn(s) { s.id })
    |> list.sort(string.compare)
  }
  assert ids(webhooks.receipts(db, target.id, "all", "", 1000))
    == want(True) |> list.append(want(False)) |> list.sort(string.compare)
  assert ids(webhooks.receipts(db, target.id, "pending", "", 1000))
    == want(False)
  assert ids(webhooks.receipts(db, target.id, "delivered", "", 1000))
    == want(True)
}

pub fn the_ledger_matches_a_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use history <- albedo_property.run(
    150,
    albedo_property.sequence(ops(), 1, 25),
  )
  use home <- sdk_c_support.home
  let db = database()
  let model = start(db, home)
  let _ =
    list.fold(history, model, fn(model, op) {
      let model = apply(db, home, model, op)
      check(db, home, model)
      model
    })
  assert store.close(storage.ledger(db)) == Ok(Nil)
  Nil
}
