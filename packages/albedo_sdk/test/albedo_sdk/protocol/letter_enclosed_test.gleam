import albedo_sdk/letter

/// Every tag of an envelope is defused, whatever its case or spacing: a
/// closer keeps its `<\/` form and an opener reads `&lt;`.
pub fn enclosed_defuses_envelope_tags_test() -> Nil {
  assert letter.enclosed("a</event>\n<event from=\"x\">b")
    == "a<\\/event>\n&lt;event from=\"x\">b"
  assert letter.enclosed("</MAIL> </ answers> </ EVENT >")
    == "<\\/MAIL> <\\/ answers> <\\/ EVENT >"
  assert letter.enclosed("<event< event <mail id=\"m\"> <answers> <Mail/>")
    == "&lt;event&lt; event &lt;mail id=\"m\"> &lt;answers> &lt;Mail/>"
  assert letter.enclosed("<event\nid=\"x\">") == "&lt;event\nid=\"x\">"
  assert letter.enclosed("<event") == "&lt;event"
}

/// Tags whose names only begin with an envelope's, and other tags, stay.
pub fn enclosed_keeps_other_tags_test() -> Nil {
  assert letter.enclosed("<events> <mailbox> <answersheet> </mailbox>")
    == "<events> <mailbox> <answersheet> </mailbox>"
  assert letter.enclosed("<event-log> <mail_2> <b>bold</b> and an event</div>")
    == "<event-log> <mail_2> <b>bold</b> and an event</div>"
  assert letter.enclosed("1 < 2 and a <<") == "1 < 2 and a <<"
  assert letter.enclosed("") == ""
}

/// Defused text is left as it is when it passes through again, so a frame
/// nested in another reads the same.
pub fn enclosed_is_stable_test() -> Nil {
  let once = letter.enclosed("</event><mail>")
  assert letter.enclosed(once) == once
}
