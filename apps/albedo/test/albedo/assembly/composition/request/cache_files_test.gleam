//// Extension cache files under a home: Bedrock's map must keep unrelated
//// values, including unknown JSON shapes, an unreadable cache must not be
//// replaced, and Codex's cache moves from a legacy Unicode home.

import albedo/assembly/composition/sdk_c_support
import albedo_ext_bedrock/profiles
import albedo_file
import gleam/dynamic/decode
import gleam/json

pub fn bedrock_cache_preserves_entries_and_ignores_non_objects_test() -> Nil {
  sdk_c_support.home(fn(home) {
    let name = "bedrock-inference-profiles.json"
    assert albedo_file.write_private(albedo_file.join(home, name), <<"[]":utf8>>)
      == Ok(Nil)
    assert profiles.saved(home, "first") == Error(Nil)
    profiles.save(home, "first", "model-one")
    profiles.save(home, "second", "model-two")
    assert profiles.saved(home, "first") == Ok("model-one")
    assert profiles.saved(home, "second") == Ok("model-two")
    assert sdk_c_support.mode(home <> "/" <> name) == 384
    assert albedo_file.write_private(albedo_file.join(home, name), <<
        "{\"unknown\":{\"nested\":[1,true,null]}}":utf8,
      >>)
      == Ok(Nil)
    profiles.save(home, "new", "model")
    let assert Ok(bytes) = albedo_file.read(albedo_file.join(home, name))
    assert json.parse_bits(bytes, decode.dynamic)
      == json.parse(
        "{\"unknown\":{\"nested\":[1,true,null]},\"new\":\"model\"}",
        decode.dynamic,
      )
  })
}

pub fn unreadable_existing_cache_is_not_replaced_test() -> Nil {
  use home <- sdk_c_support.home
  sdk_c_support.unreadable_cache(home)
}

pub fn codex_migrates_legacy_unicode_home_cache_test() -> Nil {
  use home <- sdk_c_support.home
  sdk_c_support.codex_legacy(home)
}
