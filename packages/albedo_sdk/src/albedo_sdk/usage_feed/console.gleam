//// Alibaba console session fallback. The four gateway calls may be
//// identified by API in the envelope or by their position in the batch.

import albedo_sdk/http
import albedo_sdk/usage_feed/fields.{type Object}
import albedo_sdk/usage_feed/reading.{type Http}
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const origin = "https://modelstudio.console.alibabacloud.com"

const prefix = "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/"

pub fn fetch(
  session: Object,
  location: String,
  region: String,
  config: Option(String),
  send: Http,
) -> Result(#(Object, Object), String) {
  let host =
    fields.trimmed(session, "url")
    |> option.unwrap("https://bailian-singapore-cs.alibabacloud.com")
  let base = case string.contains(host, "/data/api.json") {
    True -> host
    False -> host <> "/data/api.json"
  }
  let gateway = case string.split_once(base, "?") {
    Ok(#(url, _)) -> url
    Error(_) -> base
  }
  let headers = headers(session, location)
  let token = fields.trimmed(session, "secToken")
  let replies =
    list.map(
      ["usage", "subscription", "quota-config", "reset-card/list"],
      fn(name) {
        let api = prefix <> name
        let url =
          gateway
          <> "?action=IntlBroadScopeAspnGateway&product=sfm_bailian&"
          <> http.form_encode([#("api", api)])
          <> "&_v="
        let body = form(api, location, region, config, token)
        let #(status, raw) = send("POST", url, headers, Some(body))
        let parsed = fields.parse(raw)
        let identity =
          result.map(parsed, fn(payload) {
            let data = fields.child(payload, "data") |> result.unwrap(payload)
            fields.value(data, "api")
          })
        #(identity, status, parsed)
      },
    )
  let usage = select(replies, "usage", 0)
  let subscription = select(replies, "subscription", 1)
  case usage {
    #(_, 200, Ok(body)) ->
      Ok(#(
        unwrap(body),
        subscription.2 |> result.map(unwrap) |> result.unwrap(dict.new()),
      ))
    #(_, 200, _) -> Error("console gateway HTTP no response")
    #(_, code, _) -> Error("console gateway HTTP " <> int.to_string(code))
  }
}

type Reply =
  #(Result(String, Nil), Int, Result(Object, Nil))

fn select(replies: List(Reply), name: String, index: Int) -> Reply {
  replies
  |> list.reverse
  |> list.find(fn(reply) { reply.0 == Ok(prefix <> name) })
  |> result.lazy_or(fn() { list.drop(replies, index) |> list.first })
  |> result.unwrap(#(Error(Nil), 200, Error(Nil)))
}

pub fn unwrap(body: Object) -> Object {
  let data = fields.nested(body, "data")
  let v2 = data |> fields.nested("DataV2") |> fields.nested("data")
  case dict.has_key(v2, "data"), dict.has_key(data, "data") {
    True, _ -> fields.nested(v2, "data")
    _, True -> fields.nested(data, "data")
    _, _ -> body
  }
}

fn headers(session: Object, location: String) -> List(#(String, String)) {
  let custom =
    fields.nested(session, "headers")
    |> dict.to_list
    |> list.filter_map(fn(entry) {
      let key = fields.lowercase(entry.0)
      case key {
        "content-type" | "accept" | "origin" | "referer" -> Error(Nil)
        _ ->
          decode.run(entry.1, decode.string)
          |> result.map(fn(value) { #(key, value) })
          |> result.replace_error(Nil)
      }
    })
  list.append(custom, [
    #("content-type", "application/x-www-form-urlencoded"),
    #("accept", "*/*"),
    #("origin", origin),
    #("referer", page(location)),
  ])
}

fn page(region: String) -> String {
  origin <> "/" <> region <> "/subscription/token-plan/personal"
}

fn form(
  api: String,
  location: String,
  region: String,
  config: Option(String),
  token: Option(String),
) -> String {
  let product = case config, region {
    Some("cn"), "cn-beijing" -> "sfm_tokenplanteams_dp_cn"
    Some("intl"), "ap-southeast-1" -> "sfm_tokenplanteams_dp_intl"
    _, "cn-beijing" -> "sfm_tokenplansolo_public_cn"
    _, _ -> "sfm_tokenplansolo_public_intl"
  }
  let subscription = case api == prefix <> "subscription" {
    True -> [
      #(
        "queryInstanceInfoRequest",
        json.object([#("commodityCode", json.string(product))]),
      ),
    ]
    False -> []
  }
  let params =
    json.object([
      #("Api", json.string(api)),
      #("V", json.string("1.0")),
      #(
        "Data",
        json.object([
          #(
            "cornerstoneParam",
            json.object([
              #("protocol", json.string("V2")),
              #("console", json.string("ONE_CONSOLE")),
              #("productCode", json.string("p_efm")),
              #("domain", json.string("modelstudio.console.alibabacloud.com")),
              #("consoleSite", json.string("MODELSTUDIO_ALBABACLOUD")),
              #("xsp_lang", json.string("en-US")),
              #("feUrl", json.string(page(region))),
            ]),
          ),
          ..subscription
        ]),
      ),
    ])
  let security = case token {
    None -> []
    Some(text) -> [#("sec_token", text)]
  }
  http.form_encode([
    #("params", json.to_string(params)),
    #("region", location),
    ..security
  ])
  |> string.replace("%20", "+")
  |> string.replace("%2A", "*")
  |> string.replace("~", "%7E")
}
