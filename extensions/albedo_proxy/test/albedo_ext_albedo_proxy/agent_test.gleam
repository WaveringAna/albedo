import albedo_ext_albedo_proxy
import albedo_sdk/extension
import albedo_sdk/profiles
import gleam/list
import gleam/option.{None, Some}

pub fn only_proxy_agent_ids_select_a_remote_agent_test() -> Nil {
  let installed = [albedo_ext_albedo_proxy.extension()]
  let resolve = extension.proxied_agent(installed, "albedo-proxy", _)
  let id = "acp:omp/mine/provider/model"
  let assert Some(Ok(agent)) = resolve(id)
  assert agent.profile == "mine"
  assert agent.model == "provider/model"
  assert agent.flavor == profiles.OhMyPi
  let assert None = resolve("mine/provider/model")
  let assert None = extension.proxied_agent(installed, "openai", id)
  list.each(
    ["acp:bad/p/m", "acp:omp//m", "acp:omp/p/", "acp:generic/p"],
    fn(id) {
      let assert Some(Error(_)) = resolve(id)
      Nil
    },
  )
}
