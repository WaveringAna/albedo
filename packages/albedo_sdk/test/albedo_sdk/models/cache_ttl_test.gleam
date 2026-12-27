import albedo_sdk/cache_ttl
import albedo_sdk/model_facts
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should

fn clocked(policy: cache_ttl.Policy, tiers: List(Int)) -> cache_ttl.Entry {
  cache_ttl.Entry(
    "fixture",
    "local",
    model_facts.anything,
    policy,
    cache_ttl.Response,
    Some(list.map(tiers, cache_ttl.Tier(_, None))),
    None,
    None,
    cache_ttl.Measured,
    "",
    "",
    "",
  )
}

pub fn the_shortest_cache_mark_is_the_lifetime_test() -> Nil {
  cache_ttl.lifetime([3600, 300, 3600], Some(clocked(cache_ttl.Refresh, [60])))
  |> should.equal(Some(300))
}

pub fn without_marks_the_table_clock_is_the_lifetime_test() -> Nil {
  cache_ttl.lifetime([], Some(clocked(cache_ttl.Refresh, [1800, 3600])))
  |> should.equal(Some(1800))
  cache_ttl.lifetime([], Some(clocked(cache_ttl.Fixed, [120])))
  |> should.equal(Some(120))
}

pub fn best_effort_or_unknown_caches_have_no_lifetime_test() -> Nil {
  cache_ttl.lifetime([], Some(clocked(cache_ttl.Evict, [])))
  |> should.equal(None)
  cache_ttl.lifetime([], None) |> should.equal(None)
}
