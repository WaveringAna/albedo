import albedo_ext_discord/messages/media_refs
import albedo_property
import gleam/bit_array
import gleam/int
import gleam/option.{Some}
import qcheck

const bot = "e88a409f-ae5d-4c93-a543-afcae2600f76"

fn snowflake() -> qcheck.Generator(String) {
  qcheck.bounded_int(from: 100_000_000_000_000_000, to: 999_999_999_999_999_999)
  |> qcheck.map(int.to_string)
}

pub fn refs_preserve_identity_and_refuse_values_outside_the_message_ledger_test() -> Nil {
  let number = qcheck.bounded_int(from: 1, to: 9_223_372_036_854_775_807)
  use #(channel, message, id, other_id) <- albedo_property.run(
    100,
    qcheck.tuple4(number, number, snowflake(), snowflake()),
  )
  let location = media_refs.Location(bot, channel, message)
  let assert Some(attachment) =
    media_refs.encode(location, media_refs.Attachment, id)
  let assert Some(sticker) = media_refs.encode(location, media_refs.Sticker, id)
  assert media_refs.parse(attachment, bot)
    == Ok(media_refs.MessageAsset(location, media_refs.Attachment, id))
  assert media_refs.parse(sticker, bot)
    == Ok(media_refs.MessageAsset(location, media_refs.Sticker, id))
  assert media_refs.parse(attachment, "different-bot") == Error(Nil)
  let assert Some(other_attachment) =
    media_refs.encode(location, media_refs.Attachment, other_id)
  assert { attachment == other_attachment } == { id == other_id }

  assert media_refs.parse(
      raw_ref("1:9223372036854775808:attachment:" <> id),
      bot,
    )
    == Error(Nil)
  assert media_refs.parse(raw_ref("1:0:attachment:" <> id), bot) == Error(Nil)
  assert media_refs.parse(raw_ref("0:1:attachment:" <> id), bot) == Error(Nil)
  assert media_refs.parse(raw_ref("1:1:attachment:../../something"), bot)
    == Error(Nil)
}

pub fn arbitrary_decoded_ref_body_without_a_valid_shape_is_refused_test() -> Nil {
  use text <- albedo_property.run(100, qcheck.string())
  assert media_refs.parse(raw_ref(":" <> text), bot) == Error(Nil)
}

fn raw_ref(payload: String) -> String {
  let encoded =
    bit_array.from_string(bot <> ":" <> payload)
    |> bit_array.base64_url_encode(False)
  "discord-media." <> encoded
}

pub fn emote_refs_use_only_complete_custom_markup_test() -> Nil {
  use #(id, other_id) <- albedo_property.run(
    100,
    qcheck.tuple2(snowflake(), snowflake()),
  )
  let still = "<:still:" <> id <> ">"
  let animated = "<a:spin:" <> other_id <> ">"
  let content =
    ":fake:"
    <> id
    <> "> "
    <> still
    <> " <:bad:123> <a:unclosed:"
    <> id
    <> " "
    <> animated
    <> " "
    <> still
  let assert [first, second] = media_refs.emotes(content)
  assert first.name == "still"
  assert !first.animated
  assert media_refs.parse(first.ref, bot)
    == Ok(media_refs.CustomEmote(id, False))
  assert second.name == "spin"
  assert second.animated
  assert media_refs.parse(second.ref, "another-bot")
    == Ok(media_refs.CustomEmote(other_id, True))
}
