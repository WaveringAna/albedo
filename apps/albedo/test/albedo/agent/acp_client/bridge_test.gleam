import albedo/agent/acp_client/bridge

pub fn an_address_exists_only_while_a_listener_is_bound_test() -> Nil {
  bridge.clear()
  assert bridge.address("abc") == Error(Nil)
  bridge.publish(4321)
  assert bridge.address("abc") == Ok("http://127.0.0.1:4321/mcp/abc")
  bridge.clear()
  assert bridge.address("abc") == Error(Nil)
}
