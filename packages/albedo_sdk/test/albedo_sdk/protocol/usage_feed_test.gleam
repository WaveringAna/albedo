//// The public quota result drives polling cadence, history and Claude's
//// account rotation. Exercise it with deterministic provider responses.

import albedo_sdk/usage_feed.{type Report, Limit}
import albedo_sdk/usage_feed/alibaba
import albedo_sdk/usage_feed/poll
import albedo_sdk/usage_feed/reading.{type Http}
import gleam/bit_array
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn query(provider: String, credential: json.Json, http: Http) -> Report {
  let assert Ok(report) =
    poll.fetch_with(provider, credential, 1_700_000_000_000, http, fn(_) {
      panic as "unexpected Bailian request"
    })
  report
}

fn key() -> json.Json {
  let assert Ok(target) = usage_feed.key_target("provider", "account", "key")
  target.credential
}

pub fn codex_attributes_feature_windows_and_normalizes_reset_units_test() -> Nil {
  let payload =
    bit_array.base64_url_encode(
      <<
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"team\"}}":utf8,
      >>,
      False,
    )
  let token = "x." <> payload <> ".x"
  let report =
    query(
      "openai-codex",
      usage_feed.oauth_credential(token, [], []),
      fn(method, url, headers, body) {
        assert #(method, url, body)
          == #("GET", "https://chatgpt.com/backend-api/wham/usage", None)
        assert list.contains(headers, #("ChatGPT-Account-Id", "team"))
        assert list.contains(headers, #("Authorization", "Bearer " <> token))
        #(
          200,
          "{\"rate_limit\":{\"primary_window\":{\"reset_at\":1700000001,\"used_percent\":90}},
      \"additional_rate_limits\":[{\"metered_feature\":\"spark\",\"limit_name\":\"Fast\",
        \"rate_limit\":{\"secondary_window\":{\"limit_window_seconds\":604800,
          \"reset_after_seconds\":2,\"used_percent\":\"103\"}}}]}",
        )
      },
    )
  assert report.account_id == Some("team")
  assert report.limits
    == [
      Limit(
        "primary",
        "Primary",
        Some(90.0),
        None,
        None,
        Some(1_700_000_001_000),
        None,
        "warning",
      ),
      Limit(
        "spark.secondary",
        "Fast · Secondary",
        Some(100.0),
        Some("7d window"),
        Some(604_800),
        Some(1_700_000_002_000),
        Some("Fast"),
        "exhausted",
      ),
    ]
}

pub fn anthropic_preserves_scopes_and_reset_precision_for_rotation_test() -> Nil {
  let credential =
    usage_feed.oauth_credential("token", [#("accountId", "saved")], [])
  let report =
    query("anthropic", credential, fn(_, url, _, _) {
      case url {
        "https://api.anthropic.com/api/oauth/profile" -> #(
          200,
          "{\"account\":{\"uuid\":\"org\",\"email\":\" A@B   \"},\"organization\":{\"seat_tier\":\"pro\"}}",
        )
        "https://api.anthropic.com/api/oauth/usage" -> #(
          200,
          "{\"limits\":[{\"kind\":\"weekly_opus\",\"scope\":\"model\",\"percent\":100,
         \"resets_at\":\"2026-01-01T00:00:00.037999-0330\",\"severity\":\"critical\"},
         {\"kind\":\"session\",\"percent\":30,\"severity\":\"critical\"}],
         \"extra_usage\":{\"is_enabled\":true,\"used_credits\":2,\"monthly_limit\":8}}",
        )
        _ -> panic as "unexpected quota endpoint"
      }
    })
  assert #(report.account_id, report.email, report.plan)
    == #(Some("saved"), Some("a@b"), Some("pro"))
  let assert [weekly, session, extra] = report.limits
  assert weekly
    == Limit(
      "weekly_opus",
      "Weekly (Opus)",
      Some(100.0),
      Some("7d window"),
      Some(604_800),
      Some(1_767_238_200_037),
      Some("model"),
      "exhausted",
    )
  assert session.status == "warning"
  assert extra.used_percent == Some(25.0)
}

pub fn hyper_bills_the_selected_team_even_when_members_fail_test() -> Nil {
  let credential =
    usage_feed.oauth_credential(
      "token",
      [#("accountId", "chosen"), #("email", "saved")],
      [],
    )
  let report =
    query("hyper", credential, fn(_, url, _, _) {
      case url {
        "https://hyper.charm.land/v1/teams" -> #(
          200,
          "{\"items\":[{\"id\":\"first\"},{\"id\":\"chosen\"}]}",
        )
        "https://hyper.charm.land/v1/teams/chosen/billing" -> #(
          200,
          "{\"plan\":{\"hypercredits\":30},\"balances\":{\"plan\":{\"hypercredits\":5}},
         \"status\":\"active\",\"hypercredit_refresh\":{\"last_at\":\"2026-01-01T00:00:00Z\",\"next_at\":\"2026-01-02T00:00:00Z\"}}",
        )
        "https://hyper.charm.land/v1/teams/chosen/members" -> #(403, "")
        _ -> panic as "unexpected quota endpoint"
      }
    })
  assert report.email == Some("saved")
  let assert [limit] = report.limits
  assert limit.used_percent == Some(83.3)
  assert limit.window_seconds == Some(86_400)
  assert limit.window_label == Some("24h window")
}

pub fn unavailable_bailian_falls_back_to_the_session_plan_test() -> Nil {
  let credential =
    json.object([
      #("kind", json.string("session")),
      #("session", json.object([#("region", json.string("cn-beijing"))])),
    ])
  let assert Ok(report) =
    poll.fetch_with(
      "alibaba",
      credential,
      0,
      fn(method, url, _, body) {
        assert method == "POST"
        let assert Some(form) = body
        assert string.contains(form, "&region=cn-beijing")
        case string.contains(url, "%2Fusage&") {
          True -> #(200, "{\"data\":{\"data\":{\"per5HourPercentage\":0.6}}}")
          False -> #(200, "{\"specCode\":\"pro\"}")
        }
      },
      fn(site) {
        assert alibaba.arguments(site)
          == [
            "usage",
            "token-plan",
            "--console-region",
            "cn-beijing",
            "--console-site",
            "domestic",
            "--output",
            "json",
          ]
        #(126, "bl is not on PATH")
      },
    )
  let assert [limit] = report.limits
  assert limit.used_percent == Some(60.0)
  assert report.plan == Some("pro")
}

pub fn opencode_respects_explicit_exhaustion_without_a_percentage_test() -> Nil {
  let report =
    query("opencode-go", key(), fn(_, _, _, _) {
      #(
        200,
        "{\"usage\":{\"rolling\":{\"status\":\"RATE-LIMITED\",\"percent\":1e400},\"monthly\":{\"percent\":25}}}",
      )
    })
  let assert [rolling, monthly] = report.limits
  assert rolling.status == "exhausted"
  assert rolling.used_percent == None
  assert monthly.window_seconds == Some(2_592_000)
}

pub fn quota_numbers_may_be_text_and_unreadable_ones_lose_only_themselves_test() -> Nil {
  let report =
    query("opencode-go", key(), fn(_, _, _, _) {
      #(
        200,
        "{\"usage\":{\"rolling\":{\"percent\":\"12.5\"},\"weekly\":{\"percent\":\"40\"},\"monthly\":{\"percent\":\"many\"}}}",
      )
    })
  assert list.map(report.limits, fn(limit) { limit.used_percent })
    == [Some(12.5), Some(40.0), None]
}

pub fn provider_failures_are_report_data_without_raw_response_text_test() -> Nil {
  let assert Ok(wrong) = poll.fetch("anthropic", key(), 0)
  assert wrong.error == Some("anthropic needs an OAuth account")
  let report = query("deepseek", key(), fn(_, _, _, _) { #(401, "private") })
  assert report.error == Some("HTTP 401")
  let invalid =
    query("deepseek", key(), fn(_, _, _, _) { #(200, "{} trailing") })
  assert invalid.error == Some("usage body is not JSON")
  let empty = query("deepseek", key(), fn(_, _, _, _) { #(200, "{}") })
  assert empty.error == Some("response missing balance_infos")
}

pub fn zai_keeps_weekly_credits_separate_from_hourly_and_mcp_usage_test() -> Nil {
  let report =
    query("zai", key(), fn(method, url, headers, body) {
      assert #(method, url, body)
        == #("GET", "https://api.z.ai/api/monitor/usage/quota/limit", None)
      assert list.contains(headers, #("Authorization", "key"))
      #(
        200,
        "{\"data\":{\"level\":\"pro\",\"limits\":[
          {\"type\":\"CREDIT_LIMIT\",\"unit\":3,\"number\":5,\"usage\":80,\"currentValue\":20},
          {\"type\":\"CREDIT_LIMIT\",\"unit\":6,\"number\":1,\"percentage\":100,\"nextResetTime\":1793830124999},
          {\"type\":\"TIME_LIMIT\",\"unit\":5,\"number\":1,\"usage\":100,\"remaining\":65}]}}",
      )
    })
  let assert [session, weekly, mcp] = report.limits
  assert report.plan == Some("Pro")
  assert #(
      session.id,
      session.label,
      session.window_label,
      session.window_seconds,
      session.used_percent,
    )
    == #(
      "credit_limit:3:5",
      "Credits",
      Some("5h window"),
      Some(18_000),
      Some(25.0),
    )
  assert #(
      weekly.id,
      weekly.window_label,
      weekly.window_seconds,
      weekly.status,
      weekly.resets_at,
    )
    == #(
      "credit_limit:6:1",
      Some("7d window"),
      Some(604_800),
      "exhausted",
      Some(1_793_830_124_999),
    )
  assert #(mcp.label, mcp.window_label, mcp.window_seconds, mcp.used_percent)
    == #("MCP requests", Some("Monthly"), None, Some(35.0))
}

pub fn zai_token_plan_does_not_use_the_period_as_the_allowance_test() -> Nil {
  let report =
    query("zai", key(), fn(_, _, _, _) {
      #(
        200,
        "{\"data\":{\"limits\":[{\"type\":\"TOKENS_LIMIT\",\"unit\":6,\"number\":1,\"currentValue\":1}]}}",
      )
    })
  let assert [weekly] = report.limits
  assert #(weekly.id, weekly.label, weekly.window_seconds, weekly.used_percent)
    == #("tokens_limit:6:1", "Tokens", Some(604_800), None)
}

pub fn oversized_profile_refuses_the_whole_poll_before_healing_test() -> Nil {
  let result =
    poll.fetch_with(
      "anthropic",
      usage_feed.oauth_credential("fake", [], []),
      0,
      fn(_, url, _, _) {
        case url {
          "https://api.anthropic.com/api/oauth/usage" -> #(
            200,
            "{\"limits\":[{\"kind\":\"session\",\"percent\":100}]}",
          )
          _ -> #(200, string.repeat(" ", 8 * 1024 * 1024) <> "{}")
        }
      },
      fn(_) { panic as "unexpected Bailian request" },
    )
  assert result == Error("quota input exceeds 8 MiB")
}
