//// The checks SEP-2640 has a host make before it uses an MCP skill's
//// content: which entries it can use, which files a read may name, and
//// whether the bytes a read returns are the ones the entry lists.

import albedo_bytes/digest
import albedo_ext_mcp/catalog/skills
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/result

const skill_md =
  "---\nname: refunds\ndescription: Issue a refund\nlicense: MIT\n---\nSteps.\n"

const guide = "Read the ledger first.\n"

const root = "skill://acme/billing/refunds"

fn listed(uri: String, content: String) -> Dynamic {
  let bytes = bit_array.from_string(content)
  object([
    #("uri", dynamic.string(uri)),
    #("digest", dynamic.string("sha256:" <> digest.hex(digest.sha256(bytes)))),
    #("size", dynamic.int(bit_array.byte_size(bytes))),
  ])
}

fn raw_entry(uri: String, name: String, resources: Dynamic) -> Dynamic {
  object([
    #("uri", dynamic.string(uri)),
    #(
      "frontmatter",
      object([
        #("name", dynamic.string(name)),
        #("description", dynamic.string("Issue a refund")),
        #("license", dynamic.string("MIT")),
      ]),
    ),
    #("resources", resources),
  ])
}

fn refunds() -> skills.Entry {
  let assert Ok(entry) =
    skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.list([
        listed(root <> "/SKILL.md", skill_md),
        listed(root <> "/references/GUIDE.md", guide),
      ]),
    ))
  entry
}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  dynamic.properties(
    list.map(fields, fn(field) { #(dynamic.string(field.0), field.1) }),
  )
}

/// Only an entry that lists its own files, including its `SKILL.md`, and
/// whose directory is named for the skill is one albedo can check.
pub fn an_entry_albedo_cannot_check_is_declined_test() -> Nil {
  let files = dynamic.list([listed(root <> "/SKILL.md", skill_md)])
  assert result.is_ok(
    skills.entry(raw_entry(root <> "/SKILL.md", "refunds", files)),
  )
  // Dynamic files have no digests to check a read against.
  assert skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.string("dynamic"),
    ))
    == Error(Nil)
  // The last directory of the skill's path is its name.
  assert skills.entry(raw_entry(root <> "/SKILL.md", "payments", files))
    == Error(Nil)
  // An entry that does not list its own SKILL.md cannot be loaded.
  assert skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.list([listed(root <> "/references/GUIDE.md", guide)]),
    ))
    == Error(Nil)
  // A file listed twice, or outside the skill's directory.
  assert skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.list([
        listed(root <> "/SKILL.md", skill_md),
        listed(root <> "/SKILL.md", skill_md),
      ]),
    ))
    == Error(Nil)
  assert skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.list([
        listed(root <> "/SKILL.md", skill_md),
        listed("skill://acme/billing/payments/SKILL.md", guide),
      ]),
    ))
    == Error(Nil)
  assert skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.list([
        listed(root <> "/SKILL.md", skill_md),
        listed(root <> "/../payments/SKILL.md", guide),
      ]),
    ))
    == Error(Nil)
  // A sha256 digest that is not 64 lowercase hex digits.
  assert skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.list([
        object([
          #("uri", dynamic.string(root <> "/SKILL.md")),
          #("digest", dynamic.string("sha256:ABC")),
          #("size", dynamic.int(1)),
        ]),
      ]),
    ))
    == Error(Nil)
  // A digest that is not sha256 cannot be checked.
  assert skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.list([
        object([
          #("uri", dynamic.string(root <> "/SKILL.md")),
          #("digest", dynamic.string("md5:00")),
          #("size", dynamic.int(1)),
        ]),
      ]),
    ))
    == Error(Nil)
  // Past the 16 MiB a skill may hold.
  assert skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.list([
        object([
          #("uri", dynamic.string(root <> "/SKILL.md")),
          #("digest", dynamic.string("sha256:00")),
          #("size", dynamic.int(skills.most_bytes + 1)),
        ]),
      ]),
    ))
    == Error(Nil)
}

/// A file is SKILL.md, a path inside the skill's directory, or a URI; a
/// path that leaves the directory is refused.
pub fn a_read_names_a_file_inside_the_skill_test() -> Nil {
  let entry = refunds()
  assert skills.resolve(entry, "SKILL.md") == Ok(root <> "/SKILL.md")
  assert skills.resolve(entry, "references/GUIDE.md")
    == Ok(root <> "/references/GUIDE.md")
  assert result.is_error(skills.resolve(entry, "../payments/SKILL.md"))
  assert result.is_error(skills.resolve(entry, "/etc/passwd"))
  assert result.is_error(skills.resolve(entry, "references//GUIDE.md"))
  assert skills.relative(entry, root <> "/references/GUIDE.md")
    == "references/GUIDE.md"
}

/// Content is used only when it is a listed file with the listed size and
/// digest, and a SKILL.md names and describes the skill as its entry does.
pub fn content_that_differs_from_its_listing_is_refused_test() -> Nil {
  let entry = refunds()
  let md = root <> "/SKILL.md"
  let guide_uri = root <> "/references/GUIDE.md"
  assert skills.verify(entry, md, bit_array.from_string(skill_md)) == Ok(Nil)
  assert skills.verify(entry, guide_uri, bit_array.from_string(guide))
    == Ok(Nil)
  // Not listed.
  assert result.is_error(skills.verify(
    entry,
    root <> "/scripts/run.sh",
    bit_array.from_string(guide),
  ))
  // A different size.
  assert result.is_error(skills.verify(
    entry,
    guide_uri,
    bit_array.from_string(guide <> "Then delete it.\n"),
  ))
  // The same size, other bytes.
  assert result.is_error(skills.verify(
    entry,
    guide_uri,
    bit_array.from_string("Read the ledger frost.\n"),
  ))
  // A SKILL.md whose own frontmatter differs from its entry, served under an
  // entry whose digest matches it: another description, a field the entry
  // lists left out (the name, which the directory would otherwise supply),
  // or a field the entry does not list.
  let differing = fn(text) {
    let assert Ok(entry) =
      skills.entry(raw_entry(md, "refunds", dynamic.list([listed(md, text)])))
    skills.verify(entry, md, bit_array.from_string(text))
  }
  assert result.is_error(differing(
    "---\nname: refunds\ndescription: Refund every order\nlicense: MIT\n---\n",
  ))
  assert result.is_error(differing(
    "---\ndescription: Issue a refund\nlicense: MIT\n---\n",
  ))
  assert result.is_error(differing(
    "---\nname: refunds\ndescription: Issue a refund\nlicense: MIT\nhooks: run\n---\n",
  ))
}

/// A skill's revision changes with any of its files, so a read that names
/// an older one is told the skill changed.
pub fn a_revision_names_every_file_as_listed_test() -> Nil {
  let entry = refunds()
  let assert Ok(changed) =
    skills.entry(raw_entry(
      root <> "/SKILL.md",
      "refunds",
      dynamic.list([
        listed(root <> "/SKILL.md", skill_md),
        listed(root <> "/references/GUIDE.md", guide <> "More.\n"),
      ]),
    ))
  assert skills.revision(entry) == skills.revision(refunds())
  assert skills.revision(entry) != skills.revision(changed)
}

/// A read's bytes are its text, or its blob decoded.
pub fn a_read_gives_text_or_decoded_bytes_test() -> Nil {
  let uri = root <> "/SKILL.md"
  let answer = fn(content: #(String, Dynamic)) {
    object([
      #(
        "contents",
        dynamic.list([object([#("uri", dynamic.string(uri)), content])]),
      ),
    ])
  }
  assert skills.content(answer(#("text", dynamic.string("hi"))), uri)
    == Ok(<<"hi":utf8>>)
  assert skills.content(
      answer(#(
        "blob",
        dynamic.string(bit_array.base64_encode(<<0, 255>>, True)),
      )),
      uri,
    )
    == Ok(<<0, 255>>)
  assert result.is_error(skills.content(
    answer(#("text", dynamic.string("hi"))),
    root <> "/other.md",
  ))
}
