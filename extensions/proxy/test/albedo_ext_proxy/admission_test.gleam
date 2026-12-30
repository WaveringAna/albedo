//// Who daemon ingress admits to the proxy, before it reads a body. Only the
//// public routes (models, chat completions, Messages and files) may be
//// opened to local callers without the daemon's token, and only when the
//// operator sets ALBEDO_PROXY_ALLOW_ANONYMOUS=1. The defects: an anonymous
//// route by default, an opt-in that opens the proxy's other routes, or a
//// body limit on a POST route: a cap is the Go front's opt-in, so the daemon
//// refuses no request carrying images or an upload for its size.

import albedo_env
import albedo_ext_proxy
import albedo_sdk/extension.{Admission, DaemonToken, LocalAccess, RelayAdmission}
import gleam/http.{type Method, Delete, Get, Post}
import gleam/list
import gleam/option.{None, Some}

const anonymous = "ALBEDO_PROXY_ALLOW_ANONYMOUS"

fn admit(path: List(String), method: Method) -> extension.Admission {
  let assert Ok(service) =
    list.find_map(albedo_ext_proxy.extension().plugins, fn(plugin) {
      case plugin {
        extension.ServicePlugin(service) -> Ok(service)
        _ -> Error(Nil)
      }
    })
  service.admission(path, method)
}

fn admissions() -> List(extension.Admission) {
  [
    admit(["v1", "acp"], Get),
    admit(["v1", "models"], Get),
    admit(["v1", "models", "profile", "model"], Get),
    admit(["v1", "chat", "completions"], Post),
    admit(["v1", "messages"], Post),
    admit(["v1", "files"], Post),
    admit(["v1", "files"], Get),
    admit(["v1", "files", "file_1"], Get),
    admit(["v1", "files", "file_1"], Delete),
    admit(["v1", "files", "file_1", "content"], Get),
    admit(["v1", "missing"], Get),
    admit(["v1", "missing"], Post),
    admit(["v1", "chat", "completions"], Delete),
  ]
}

pub fn only_the_public_routes_open_and_only_on_opt_in_test() -> Nil {
  let previous = albedo_env.lookup(anonymous)
  albedo_env.unset(anonymous)
  let closed = admissions()
  albedo_env.set(anonymous, "1")
  let opened = admissions()
  albedo_env.set(anonymous, "true")
  let misspelt = admissions()
  case previous {
    Some(value) -> albedo_env.set(anonymous, value)
    None -> albedo_env.unset(anonymous)
  }
  // The largest integer JSON clients count exactly: no body reaches it.
  let any_size = 9_007_199_254_740_991
  let routes = fn(authorization) {
    [
      RelayAdmission(DaemonToken, 0),
      RelayAdmission(authorization, 65_536),
      RelayAdmission(authorization, 65_536),
      RelayAdmission(authorization, any_size),
      RelayAdmission(authorization, any_size),
      RelayAdmission(authorization, any_size),
      RelayAdmission(authorization, 65_536),
      RelayAdmission(authorization, 65_536),
      RelayAdmission(authorization, 65_536),
      Admission(DaemonToken, 65_536),
      Admission(DaemonToken, 65_536),
      Admission(DaemonToken, 65_536),
      Admission(DaemonToken, 65_536),
    ]
  }
  assert closed == routes(DaemonToken)
  assert misspelt == routes(DaemonToken)
  assert opened == routes(LocalAccess)
}
