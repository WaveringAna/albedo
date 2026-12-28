//// Derived summary tree. The transcript remains the authority for every leaf.

import albedo_clock
import albedo_lcm/generated/sql/graph_sql
import albedo_sdk/compaction
import albedo_sdk/follow
import albedo_sdk/history
import albedo_sdk/storage
import albedo_sqlite
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// `cut_off` is true when the summarizer's output limit stopped the reply
/// that wrote `summary` (`compaction.Summary`). `written_by` is the provider
/// request that wrote it, or `None` for a node written before requests were
/// linked or without a call of its own.
pub type Node {
  Node(
    id: Int,
    depth: Int,
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Bool,
    written_by: Option(Int),
  )
}

pub type Leaf {
  Leaf(
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Bool,
    written_by: Option(Int),
  )
}

fn node_from_row(row: graph_sql.NodeRow) -> Node {
  Node(
    row.id,
    row.depth,
    row.first_seq,
    row.last_seq,
    row.summary,
    row.cut_off != 0,
    row.written_by,
  )
}

/// A memory `persistent-agent` formed ahead of need: written, but not shown
/// yet. Publishing it makes it a depth-0 node and moves the cursor past it.
pub type Pending {
  Pending(
    id: Int,
    first_seq: Int,
    last_seq: Int,
    summary: String,
    cut_off: Bool,
    written_by: Option(Int),
  )
}

/// How a node's text is written: as a spec for coding work (`coding-lcm`),
/// or as the agent's own first-person memory (`persistent-agent`).
pub const spec_voice = "spec"

pub const memory_voice = "memory"

/// The tables LCM creates. `coding-lcm` and `lcm-memory` declare them, and
/// `persistent-agent` reaches them through this module.
pub const tables = [
  "lcm_compaction_state", "lcm_compaction_node", "lcm_compaction_edge",
  "lcm_pending_memory",
]

/// The owner of the LCM tables. This module's public functions run their
/// SQL under the owner's handle, which `storage.as_owner` gives a caller
/// that declares `extension.FeaturePlugin(graph.owner())`.
pub fn owner() -> storage.Owner {
  storage.owned_by("lcm-memory", tables)
}

/// The owner's handle for a caller's, reading or writing the graph of
/// `session`: refused for another session than the caller's handle is
/// bound to unless its extension declares `History` (`storage.as_owner`).
/// `None` is for work on no session's graph.
fn owned(
  caller: storage.Storage,
  session: Option(String),
) -> Result(storage.Storage, String) {
  storage.as_owner(caller, owner(), session)
}

/// The owner's handle for reading the edges below node `parent`, checked
/// against the session whose graph holds it. A node no graph holds has no
/// edges, and is checked against no session.
fn owned_below(
  caller: storage.Storage,
  parent: Int,
) -> Result(storage.Storage, String) {
  use ledger <- result.try(owned(caller, None))
  use sessions <- result.try(
    storage.reading(ledger, graph_sql.parent_session(_, parent:)),
  )
  case sessions {
    [session, ..] -> owned(caller, Some(session))
    [] -> Ok(ledger)
  }
}

pub fn initialise(caller: storage.Storage) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, None))
  // These statements bootstrap and upgrade historical schemas before the
  // generated queries can run against the current schema.
  storage.query(ledger, fn(db) {
    use _ <- result.try(graph_sql.initialise_schema(db: db))
    // Older nodes default to spec voice and have no writer link.
    storage.transaction(db, fn() {
      use nodes <- result.try(graph_sql.upgrade_nodes(db:))
      use _ <- result.try(case list.contains(nodes, "cut_off") {
        True ->
          graph_sql.backfill_node_cutoffs(db:, mark: compaction.cut_off_mark)
        False -> Ok(Nil)
      })
      use pending <- result.try(graph_sql.upgrade_pending(db:))
      case list.contains(pending, "cut_off") {
        True ->
          graph_sql.backfill_pending_cutoffs(db:, mark: compaction.cut_off_mark)
        False -> Ok(Nil)
      }
    })
  })
}

/// Moves stored summary nodes and pending memories whose `first_seq` is not
/// one of their own session's transcript rows to the session's next own row
/// within the range (`<= last_seq`). Older `persistent-agent` builds started
/// memories at `after + 1`, which could land on another session's row because
/// transcript sequences are shared. Only the graph's owning extension
/// (`lcm-memory`) may run this bulk repair. Idempotent: once repaired, nothing
/// matches.
pub fn repair_row_references(
  caller: storage.Storage,
  transcript_seq_from: fn(sqlight.Connection, String, Int) ->
    Result(Option(Int), String),
) -> Result(Int, String) {
  use <- bool.guard(
    storage.extension(caller) != "lcm-memory",
    Error("only lcm-memory may run bulk LCM row repair"),
  )
  use ledger <- result.try(owned(caller, None))
  storage.query(ledger, fn(db) {
    storage.transaction(db, fn() {
      repair_row_references_in_tx(db, transcript_seq_from)
    })
  })
}

fn repair_row_references_in_tx(
  db: sqlight.Connection,
  transcript_seq_from: fn(sqlight.Connection, String, Int) ->
    Result(Option(Int), String),
) -> Result(Int, String) {
  use installed <- result.try(graph_sql.installed_count(db))
  case installed {
    [0] -> Ok(0)
    [1] -> {
      use starts <- result.try(graph_sql.list_row_starts(db))
      list.try_fold(starts, 0, fn(total, start) {
        repair_row_start(
          db,
          transcript_seq_from,
          total,
          start.session,
          start.first_seq,
        )
      })
    }
    _ -> Error("could not inspect installed LCM storage")
  }
}

fn repair_row_start(
  db: sqlight.Connection,
  transcript_seq_from: fn(sqlight.Connection, String, Int) ->
    Result(Option(Int), String),
  total: Int,
  session: String,
  first_seq: Int,
) -> Result(Int, String) {
  use own <- result.try(transcript_seq_from(db, session, first_seq))
  case own {
    Some(next) if next > first_seq -> {
      use nodes <- result.try(graph_sql.repair_node_first_seq(
        db,
        next_seq: next,
        session:,
        old_seq: first_seq,
      ))
      use pending <- result.map(graph_sql.repair_pending_first_seq(
        db,
        next_seq: next,
        session:,
        old_seq: first_seq,
      ))
      total + list.length(nodes) + list.length(pending)
    }
    _ -> Ok(total)
  }
}

/// Deletes a session's summary graph, edges first: they reference its nodes,
/// or skips when the LCM storage tables have not been installed yet.
pub fn forget_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use installed <- result.try(graph_sql.installed_count(db))
  case installed {
    [0] -> Ok(Nil)
    [1] -> {
      use _ <- result.try(graph_sql.delete_session_edges(db, session:))
      use _ <- result.try(graph_sql.delete_session_state(db, session:))
      use _ <- result.try(graph_sql.delete_session_nodes(db, session:))
      graph_sql.delete_session_pending(db, session:)
    }
    _ -> Error("could not inspect installed LCM storage")
  }
}

fn only_row(rows: List(a)) -> Option(a) {
  case rows {
    [row] -> Some(row)
    _ -> None
  }
}

fn flag(value: Bool) -> Int {
  use <- bool.guard(when: value, return: 1)
  0
}

pub fn last_seq(
  caller: storage.Storage,
  session: String,
) -> Result(Int, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.reading(ledger, graph_sql.read_last_seq(_, session:))
  |> result.map(read_last_seq_rows)
}

pub fn frontier(
  caller: storage.Storage,
  session: String,
) -> Result(List(Node), String) {
  frontier_with_voices(caller, session)
  |> result.map(list.map(_, fn(entry) { entry.0 }))
}

/// Read each frontier node and its voice together for memory reform.
pub fn frontier_with_voices(
  caller: storage.Storage,
  session: String,
) -> Result(List(#(Node, String)), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.reading(ledger, graph_sql.frontier(_, session:))
  |> result.map(list.map(_, voiced_node))
}

/// Inspect `session`'s LCM state on an open read connection (such as a shared
/// `history.in_snapshot` checkout), returning `#(storage_available, last_seq,
/// frontier)` without acquiring additional store checkouts.
pub fn saved_in(
  caller: storage.Storage,
  db: sqlight.Connection,
  session: String,
) -> Result(#(Bool, Int, List(Node)), String) {
  use _ <- result.try(owned(caller, Some(session)))
  use installed <- result.try(graph_sql.installed_count(db))
  case installed {
    [0] -> Ok(#(False, 0, []))
    [1] -> {
      use seq_rows <- result.try(graph_sql.read_last_seq(db, session:))
      use frontier_rows <- result.try(graph_sql.frontier(db, session:))
      let nodes = list.map(frontier_rows, fn(row) { voiced_node(row).0 })
      Ok(#(True, read_last_seq_rows(seq_rows), nodes))
    }
    _ -> Error("could not inspect installed LCM storage")
  }
}

fn voiced_node(row: graph_sql.VoicedNodeRow) -> #(Node, String) {
  #(
    Node(
      row.id,
      row.depth,
      row.first_seq,
      row.last_seq,
      row.summary,
      row.cut_off != 0,
      row.written_by,
    ),
    row.voice,
  )
}

fn read_last_seq_rows(rows: List(Int)) -> Int {
  case rows {
    [last_seq] -> last_seq
    _ -> 0
  }
}

pub fn node(
  caller: storage.Storage,
  session: String,
  id: Int,
) -> Result(Option(Node), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.reading(ledger, graph_sql.read_node(_, session:, id:))
  |> result.map(list.map(_, node_from_row))
  |> result.map(only_row)
}

pub fn child_nodes(
  caller: storage.Storage,
  parent: Int,
) -> Result(List(Node), String) {
  use ledger <- result.try(owned_below(caller, parent))
  storage.reading(ledger, graph_sql.child_nodes(_, parent:))
  |> result.map(list.map(_, node_from_row))
}

/// Keep the graph in step with a forked or truncated transcript.
pub fn follow(
  context: follow.Context,
  change: follow.Change,
) -> Result(Nil, String) {
  let db = context.db
  case change {
    follow.Forked(source, branch, checkpoint, source_seqs, branch_seqs) ->
      inherit_fork_prefix(
        db,
        source,
        branch,
        checkpoint,
        source_seqs,
        branch_seqs,
      )
    follow.Truncated(session, keep_through) ->
      truncate(db, session, keep_through)
    follow.WorktreeRemoved(..) | follow.WorktreeCreated -> Ok(Nil)
  }
}

/// Copy only summary nodes and pending memories whose complete source span
/// survives a transcript fork. The fork transaction owns this connection, so either transcript and
/// remapped graph both commit or neither does. A node crossing the checkpoint
/// is omitted; its complete children can still become the branch frontier.
fn inherit_fork_prefix(
  db: sqlight.Connection,
  source: String,
  branch: String,
  checkpoint: Int,
  source_seqs: List(Int),
  branch_seqs: List(Int),
) -> Result(Nil, String) {
  use installed <- result.try(graph_sql.installed_count(db))
  use nodes <- result.try(case installed {
    [0] -> Ok([])
    [1] -> graph_sql.fork_nodes(db, session: source, checkpoint:)
    _ -> Error("could not inspect installed LCM storage")
  })
  use _ <- result.try(case nodes {
    [] -> Ok(Nil)
    _ ->
      inherit_nodes(
        db,
        source,
        branch,
        checkpoint,
        source_seqs,
        branch_seqs,
        nodes,
      )
  })
  case installed {
    [1] ->
      inherit_pending(db, source, branch, checkpoint, source_seqs, branch_seqs)
    _ -> Ok(Nil)
  }
}

/// Copy the pending memories whose whole span survives the fork, as a
/// rewind keeps them, with their rows remapped to the branch's.
fn inherit_pending(
  db: sqlight.Connection,
  source: String,
  branch: String,
  checkpoint: Int,
  source_seqs: List(Int),
  branch_seqs: List(Int),
) -> Result(Nil, String) {
  use pending <- result.try(graph_sql.fork_pending(
    db,
    session: source,
    checkpoint:,
  ))
  use <- bool.guard(pending == [], Ok(Nil))
  use seq_map <- result.try(
    list.strict_zip(source_seqs, branch_seqs)
    |> result.map(dict.from_list)
    |> result.replace_error("fork transcript copy changed its source row count"),
  )
  list.try_each(pending, fn(memory) {
    use first <- result.try(mapped_start(
      seq_map,
      source_seqs,
      memory.first_seq,
      memory.last_seq,
    ))
    use last <- result.try(mapped(seq_map, memory.last_seq))
    graph_sql.insert_pending(
      db,
      session: branch,
      first_seq: first,
      last_seq: last,
      summary: memory.summary,
      cut_off: flag(memory.cut_off != 0),
      written_by: memory.written_by,
    )
  })
}

fn inherit_nodes(
  db: sqlight.Connection,
  source: String,
  branch: String,
  checkpoint: Int,
  source_seqs: List(Int),
  branch_seqs: List(Int),
  nodes: List(graph_sql.VoicedNodeRow),
) -> Result(Nil, String) {
  use seq_map <- result.try(
    list.strict_zip(source_seqs, branch_seqs)
    |> result.map(dict.from_list)
    |> result.replace_error("fork transcript copy changed its source row count"),
  )
  use node_map <- result.try(
    list.try_fold(nodes, dict.new(), fn(node_map, node) {
      use first <- result.try(mapped_start(
        seq_map,
        source_seqs,
        node.first_seq,
        node.last_seq,
      ))
      use last <- result.try(mapped(seq_map, node.last_seq))
      use id <- result.try(insert_node(
        db,
        branch,
        node.depth,
        first,
        last,
        node.summary,
        node.cut_off != 0,
        node.written_by,
        node.voice,
      ))
      Ok(dict.insert(node_map, node.id, id))
    }),
  )
  use edges <- result.try(graph_sql.fork_edges(db, session: source, checkpoint:))
  use _ <- result.try(
    list.try_each(edges, fn(edge) {
      use child <- result.try(mapped(node_map, edge.child))
      use parent <- result.try(mapped(node_map, edge.parent))
      graph_sql.insert_edge(db, child:, parent:, position: edge.position)
    }),
  )
  let covered =
    list.fold(nodes, 0, fn(highest, node) {
      case node.depth == 0 {
        True -> int.max(highest, node.last_seq)
        False -> highest
      }
    })
  case covered {
    0 -> Ok(Nil)
    covered -> {
      use remapped <- result.try(mapped(seq_map, covered))
      graph_sql.insert_state(db, session: Some(branch), last_seq: remapped)
    }
  }
}

/// The branch's row for the start of a range. Older versions saved a start
/// that was another session's row (see `owns_rows`); it maps to the session's
/// next own row within the range, which is where the range's own rows begin.
fn mapped_start(
  mapping: Dict(Int, Int),
  source_seqs: List(Int),
  original: Int,
  last_seq: Int,
) -> Result(Int, String) {
  case dict.get(mapping, original) {
    Ok(seq) -> Ok(seq)
    Error(Nil) ->
      case
        list.find(source_seqs, fn(seq) { seq > original && seq <= last_seq })
      {
        Ok(next) -> mapped(mapping, next)
        Error(Nil) -> mapped(mapping, original)
      }
  }
}

fn mapped(mapping: Dict(Int, Int), original: Int) -> Result(Int, String) {
  dict.get(mapping, original)
  |> result.replace_error("fork has no matching source row")
}

/// Drop the summary nodes whose source span reaches past `keep_through`, with
/// their edges, once the transcript rows after it are gone. Complete children
/// of a dropped parent stay and become the frontier again, as in a fork, and
/// the cursor falls back to the last row a surviving leaf covers.
fn truncate(
  db: sqlight.Connection,
  session: String,
  keep_through: Int,
) -> Result(Nil, String) {
  use installed <- result.try(graph_sql.installed_count(db))
  case installed {
    [0] -> Ok(Nil)
    [1] -> {
      use _ <- result.try(graph_sql.truncate_edges(db, session:, keep_through:))
      use _ <- result.try(graph_sql.truncate_nodes(db, session:, keep_through:))
      use _ <- result.try(graph_sql.truncate_pending(
        db,
        session:,
        keep_through:,
      ))
      use _ <- result.try(graph_sql.delete_empty_state(db, session:))
      graph_sql.rewind_state(db, session: Some(session))
    }
    _ -> Error("could not inspect installed LCM storage")
  }
}

/// A failed summary never advances the cursor. Persist a complete successful
/// batch and its last covered source in one transaction.
pub fn save_leaves(
  caller: storage.Storage,
  session: String,
  leaves: List(Leaf),
) -> Result(Nil, String) {
  save_leaves_as(caller, session, leaves, spec_voice)
}

/// `save_leaves`, written in `voice`.
pub fn save_leaves_as(
  caller: storage.Storage,
  session: String,
  leaves: List(Leaf),
  voice: String,
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  case list.last(leaves) {
    Error(_) -> Ok(Nil)
    Ok(last) ->
      storage.query(ledger, fn(db) {
        storage.transaction(db, fn() {
          use _ <- result.try(
            list.try_each(leaves, fn(leaf) {
              use _ <- result.try(owns_rows_in(
                ledger,
                db,
                session,
                leaf.first_seq,
                leaf.last_seq,
              ))
              insert_node(
                db,
                session,
                0,
                leaf.first_seq,
                leaf.last_seq,
                leaf.summary,
                leaf.cut_off,
                leaf.written_by,
                voice,
              )
              |> result.replace(Nil)
            }),
          )
          graph_sql.upsert_state(
            db,
            session: Some(session),
            last_seq: last.last_seq,
          )
        })
      })
  }
}

/// Condensed nodes point to existing children; leaf ranges still lead directly
/// to the immutable transcript. Only one parent can claim each child.
pub fn save_parent(
  caller: storage.Storage,
  session: String,
  children: List(Node),
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
) -> Result(Int, String) {
  save_parent_as(
    caller,
    session,
    children,
    summary,
    cut_off,
    written_by,
    spec_voice,
  )
}

/// `save_parent`, written in `voice`.
pub fn save_parent_as(
  caller: storage.Storage,
  session: String,
  children: List(Node),
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
  voice: String,
) -> Result(Int, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  use <- bool.guard(
    when: children == [],
    return: Error("LCM needs at least one node to condense"),
  )
  storage.query(ledger, fn(db) {
    storage.transaction(db, fn() {
      save_parent_in_tx(
        ledger,
        db,
        session,
        children,
        summary,
        cut_off,
        written_by,
        voice,
      )
    })
  })
}

fn save_parent_in_tx(
  ledger: storage.Storage,
  db: sqlight.Connection,
  session: String,
  children: List(Node),
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
  voice: String,
) -> Result(Int, String) {
  use stored <- result.try(
    list.try_map(children, fn(child) {
      use rows <- result.try(graph_sql.read_node(db, session:, id: child.id))
      case rows {
        [row] -> Ok(row)
        _ ->
          Error(
            "child node "
            <> int.to_string(child.id)
            <> " does not belong to session "
            <> session,
          )
      }
    }),
  )
  case stored, list.last(stored) {
    [first, ..], Ok(last) -> {
      use first_seq <- result.try(resolve_start_in(
        ledger,
        db,
        session,
        first.first_seq,
        last.last_seq,
      ))
      let depth =
        1
        + list.fold(stored, 0, fn(highest, child) {
          int.max(highest, child.depth)
        })
      use parent <- result.try(insert_node(
        db,
        session,
        depth,
        first_seq,
        last.last_seq,
        summary,
        cut_off,
        written_by,
        voice,
      ))
      use _ <- result.try(
        stored
        |> list.index_map(fn(child, position) { #(child.id, position) })
        |> list.try_each(fn(item) {
          graph_sql.insert_edge(db, child: item.0, parent:, position: item.1)
        }),
      )
      Ok(parent)
    }
    _, _ -> Error("LCM needs at least one node to condense")
  }
}

fn insert_node(
  db: sqlight.Connection,
  session: String,
  depth: Int,
  first: Int,
  last: Int,
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
  voice: String,
) -> Result(Int, String) {
  use rows <- result.try(graph_sql.insert_node(
    db,
    session:,
    depth:,
    first_seq: first,
    last_seq: last,
    summary:,
    cut_off: flag(cut_off),
    written_by:,
    voice:,
  ))
  case rows {
    [id] -> Ok(id)
    _ -> Error("LCM node insert returned no identity")
  }
}

pub type NodeListPage {
  NodeListPage(total: Int, nodes: List(#(Node, Bool)))
}

/// Count and fetch one node page in the same store turn. Frontier membership
/// is determined for returned nodes without loading every summary.
pub fn list_page(
  caller: storage.Storage,
  session: String,
  limit: Int,
  offset: Int,
) -> Result(NodeListPage, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.snapshot(ledger, fn(db) {
    use total <- result.try(
      graph_sql.count_nodes(db, session:)
      |> albedo_sqlite.first(missing: "could not count LCM nodes"),
    )
    use nodes <- result.try(graph_sql.list_nodes(
      db,
      session:,
      page_limit: limit,
      page_offset: offset,
    ))
    Ok(NodeListPage(
      total,
      list.map(nodes, fn(row) {
        #(
          Node(
            row.id,
            row.depth,
            row.first_seq,
            row.last_seq,
            row.summary,
            row.cut_off != 0,
            row.written_by,
          ),
          row.frontier == 1,
        )
      }),
    ))
  })
}

pub type NodeSearchPage {
  NodeSearchPage(count: Int, nodes: List(Node))
}

/// Unicode matching remains in Gleam; SQLite lower only folds ASCII. Count
/// every match in the scoped range while retaining only the requested page.
pub fn search_page(
  caller: storage.Storage,
  session: String,
  scope: Option(Node),
  needle: String,
  limit: Int,
  offset: Int,
) -> Result(NodeSearchPage, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  let predicates = case scope {
    None -> []
    Some(node) -> [
      #(graph_sql.search_span_predicate, [
        sqlight.int(node.first_seq),
        sqlight.int(node.last_seq),
      ]),
    ]
  }
  use upper <- result.try(
    storage.reading(ledger, graph_sql.search_upper(db: _, predicates:, session:))
    |> result.map(only_row),
  )
  let read_page = fn(db, after, upper) {
    case scope {
      None ->
        graph_sql.search_nodes(db, session:, after_id: after, upper_id: upper)
      Some(node) ->
        graph_sql.search_scoped_nodes(
          db,
          session:,
          first_seq: node.first_seq,
          last_seq: node.last_seq,
          after_id: after,
          upper_id: upper,
        )
    }
    |> result.map(list.map(_, node_from_row))
  }
  search_node_pages(
    ledger,
    read_page,
    option.unwrap(upper, 0),
    0,
    needle,
    limit,
    offset,
    NodeSearchPage(0, []),
  )
  |> result.map(fn(page) {
    NodeSearchPage(page.count, list.reverse(page.nodes))
  })
}

fn search_node_pages(
  ledger: storage.Storage,
  read_page: fn(sqlight.Connection, Int, Int) -> Result(List(Node), String),
  upper: Int,
  after: Int,
  needle: String,
  limit: Int,
  offset: Int,
  page: NodeSearchPage,
) -> Result(NodeSearchPage, String) {
  use nodes <- result.try(
    storage.reading(ledger, fn(db) { read_page(db, after, upper) }),
  )
  let page =
    list.fold(nodes, page, fn(page, node) {
      case string.contains(string.lowercase(node.summary), needle) {
        False -> page
        True -> {
          let kept = case page.count >= offset && page.count - offset < limit {
            True -> [node, ..page.nodes]
            False -> page.nodes
          }
          NodeSearchPage(page.count + 1, kept)
        }
      }
    })
  case list.last(nodes) {
    Error(_) -> Ok(page)
    Ok(last) ->
      case list.length(nodes) < 128 {
        True -> Ok(page)
        False ->
          search_node_pages(
            ledger,
            read_page,
            upper,
            last.id,
            needle,
            limit,
            offset,
            page,
          )
      }
  }
}

/// The first frontier node covering each requested source, in frontier order.
/// Only IDs are read; retrieval pages do not need every frontier summary.
pub fn covering_nodes(
  caller: storage.Storage,
  session: String,
  seqs: List(Int),
) -> Result(Dict(Int, Int), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.snapshot(ledger, read_covering_nodes(_, session, seqs))
}

fn read_covering_nodes(
  db: sqlight.Connection,
  session: String,
  seqs: List(Int),
) -> Result(Dict(Int, Int), String) {
  case seqs {
    // Several hits share a scan of the frontier. With only one or two
    // hits the ordered lookup can stop early.
    [_, _, _, ..] -> {
      let seqs_json =
        "[" <> string.join(list.map(seqs, int.to_string), ",") <> "]"
      use rows <- result.map(graph_sql.covering_nodes(
        db,
        session:,
        seqs: seqs_json,
      ))
      list.fold(rows, dict.new(), fn(found, row) {
        case row.node {
          Some(id) -> dict.insert(found, row.seq, id)
          None -> found
        }
      })
    }
    _ ->
      list.try_fold(seqs, dict.new(), fn(found, seq) {
        use rows <- result.try(graph_sql.covering_node(db, session:, seq:))
        Ok(case rows {
          [id] -> dict.insert(found, seq, id)
          _ -> found
        })
      })
  }
}

/// The memories formed ahead of need and not yet published, oldest first.
pub fn pending(
  caller: storage.Storage,
  session: String,
) -> Result(List(Pending), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.reading(ledger, graph_sql.list_pending(_, session:))
  |> result.map(
    list.map(_, fn(row) {
      Pending(
        row.id,
        row.first_seq,
        row.last_seq,
        row.summary,
        row.cut_off != 0,
        row.written_by,
      )
    }),
  )
}

/// Refuses an inverted range or one whose first or last row is not one of
/// `session`'s, checked on the writer's connection so a concurrent rewind
/// cannot slip between validation and insert.
fn owns_rows_in(
  ledger: storage.Storage,
  db: sqlight.Connection,
  session: String,
  first_seq: Int,
  last_seq: Int,
) -> Result(Nil, String) {
  use <- bool.guard(
    first_seq > last_seq,
    Error(
      "source range "
      <> int.to_string(first_seq)
      <> ".."
      <> int.to_string(last_seq)
      <> " is inverted",
    ),
  )
  use _ <- result.try(owns_row_in(ledger, db, session, first_seq))
  owns_row_in(ledger, db, session, last_seq)
}

fn owns_row_in(
  ledger: storage.Storage,
  db: sqlight.Connection,
  session: String,
  seq: Int,
) -> Result(Nil, String) {
  use found <- result.try(history.seqs_in(ledger, db, session, seq - 1, 1))
  case found {
    [row] if row == seq -> Ok(Nil)
    _ ->
      Error(
        "source row "
        <> int.to_string(seq)
        <> " is not a row of session "
        <> session,
      )
  }
}

/// Validates `last_seq` as one of `session`'s own rows and resolves `first_seq`
/// to `session`'s first own row at or after `first_seq` within `last_seq`, so
/// stored legacy rows imported live from an older daemon normalize in place
/// inside the write transaction.
fn resolve_start_in(
  ledger: storage.Storage,
  db: sqlight.Connection,
  session: String,
  first_seq: Int,
  last_seq: Int,
) -> Result(Int, String) {
  use <- bool.guard(
    first_seq > last_seq,
    Error(
      "source range "
      <> int.to_string(first_seq)
      <> ".."
      <> int.to_string(last_seq)
      <> " is inverted",
    ),
  )
  use _ <- result.try(owns_row_in(ledger, db, session, last_seq))
  use found <- result.try(history.seqs_in(ledger, db, session, first_seq - 1, 1))
  case found {
    [row] if row <= last_seq -> Ok(row)
    _ ->
      Error(
        "source row "
        <> int.to_string(first_seq)
        <> " is not a row of session "
        <> session,
      )
  }
}

/// Keeps a memory formed ahead of need. It changes nothing a request shows.
pub fn save_pending(
  caller: storage.Storage,
  session: String,
  first_seq: Int,
  last_seq: Int,
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.query(ledger, fn(db) {
    storage.transaction(db, fn() {
      use _ <- result.try(owns_rows_in(ledger, db, session, first_seq, last_seq))
      graph_sql.insert_pending(
        db,
        session:,
        first_seq:,
        last_seq:,
        summary:,
        cut_off: flag(cut_off),
        written_by:,
      )
    })
  })
}

/// Pending memories become depth-0 memory nodes in one transaction, and the
/// cursor moves past the last; `stale` pending memories are dropped with
/// them, so none ever overlaps what is published. Each ready memory is loaded
/// from `session`'s stored rows inside the transaction and its start is
/// normalized to an owned row within `last_seq`.
pub fn publish(
  caller: storage.Storage,
  session: String,
  ready: List(Pending),
  stale: List(Pending),
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  case ready {
    [] ->
      case stale {
        [] -> Ok(Nil)
        _ ->
          storage.query(ledger, fn(db) { delete_pending(db, session, stale) })
      }
    _ ->
      storage.query(ledger, fn(db) {
        storage.transaction(db, fn() {
          use existing <- result.try(graph_sql.list_pending(db, session:))
          let by_id =
            dict.from_list(list.map(existing, fn(row) { #(row.id, row) }))
          use stored <- result.try(
            list.try_map(ready, fn(memory) {
              dict.get(by_id, memory.id)
              |> result.replace_error(
                "pending memory "
                <> int.to_string(memory.id)
                <> " does not belong to session "
                <> session,
              )
            }),
          )
          use _ <- result.try(
            list.try_each(stored, fn(memory) {
              use first_seq <- result.try(resolve_start_in(
                ledger,
                db,
                session,
                memory.first_seq,
                memory.last_seq,
              ))
              insert_node(
                db,
                session,
                0,
                first_seq,
                memory.last_seq,
                memory.summary,
                memory.cut_off != 0,
                memory.written_by,
                memory_voice,
              )
              |> result.replace(Nil)
            }),
          )
          use _ <- result.try(delete_pending(
            db,
            session,
            list.append(ready, stale),
          ))
          case list.last(stored) {
            Ok(last) ->
              graph_sql.upsert_state(
                db,
                session: Some(session),
                last_seq: last.last_seq,
              )
            Error(_) -> Ok(Nil)
          }
        })
      })
  }
}

fn delete_pending(
  db: sqlight.Connection,
  session: String,
  memories: List(Pending),
) -> Result(Nil, String) {
  list.try_each(memories, fn(memory) {
    graph_sql.delete_pending(db, session:, id: memory.id)
  })
}

/// Rewrites one node's text in the agent's own voice, keeping its place,
/// its source range and its children.
pub fn reform(
  caller: storage.Storage,
  session: String,
  id: Int,
  summary: String,
  cut_off: Bool,
  written_by: Option(Int),
) -> Result(Nil, String) {
  use ledger <- result.try(owned(caller, Some(session)))
  storage.writing(ledger, graph_sql.reform_node(
    _,
    summary:,
    cut_off: flag(cut_off),
    written_by:,
    voice: memory_voice,
    session:,
    id:,
  ))
}

/// When the first and the last source row of each node were written, in
/// milliseconds; a node whose rows are gone is left out.
pub fn spans(
  caller: storage.Storage,
  session: String,
  nodes: List(Node),
) -> Result(Dict(Int, #(Int, Int)), String) {
  use ledger <- result.try(owned(caller, Some(session)))
  use found <- result.map(history.spans(
    ledger,
    session,
    list.map(nodes, fn(node) { #(node.first_seq, node.last_seq) }),
  ))
  list.zip(nodes, found)
  |> list.fold(dict.new(), fn(spans, pair) {
    case pair {
      #(node, Some(span)) -> dict.insert(spans, node.id, span)
      #(_, None) -> spans
    }
  })
}

/// A moment in the daemon machine's local time with its offset and weekday
/// ("Sun Nov 1 2026, 8:53am UTC-5"). It never says "today", so a memory's
/// header reads the same on every later request.
pub fn stamp(ms: Int) -> String {
  let albedo_clock.LocalParts(
    #(year, month_number, day),
    #(hour, minute, _),
    weekday,
    offset,
  ) = albedo_clock.local_parts(ms)
  let weekday = case weekday {
    1 -> "Mon"
    2 -> "Tue"
    3 -> "Wed"
    4 -> "Thu"
    5 -> "Fri"
    6 -> "Sat"
    _ -> "Sun"
  }
  weekday
  <> " "
  <> month(month_number)
  <> " "
  <> int.to_string(day)
  <> " "
  <> int.to_string(year)
  <> ", "
  <> time_text(hour, minute, offset)
}

fn two(value: Int) -> String {
  string.pad_start(int.to_string(value), 2, "0")
}

fn month(value: Int) -> String {
  case value {
    1 -> "Jan"
    2 -> "Feb"
    3 -> "Mar"
    4 -> "Apr"
    5 -> "May"
    6 -> "Jun"
    7 -> "Jul"
    8 -> "Aug"
    9 -> "Sep"
    10 -> "Oct"
    11 -> "Nov"
    _ -> "Dec"
  }
}

fn time_text(hour: Int, minute: Int, offset: Int) -> String {
  let half = case hour < 12 {
    True -> "am"
    False -> "pm"
  }
  let hour = case hour % 12 {
    0 -> 12
    hour_12 -> hour_12
  }
  int.to_string(hour) <> ":" <> two(minute) <> half <> " " <> zone(offset)
}

fn zone(minutes: Int) -> String {
  case minutes {
    0 -> "UTC"
    _ -> {
      let sign = case minutes < 0 {
        True -> "-"
        False -> "+"
      }
      let minutes = int.absolute_value(minutes)
      "UTC"
      <> sign
      <> int.to_string(minutes / 60)
      <> case minutes % 60 {
        0 -> ""
        rest -> ":" <> two(rest)
      }
    }
  }
}
