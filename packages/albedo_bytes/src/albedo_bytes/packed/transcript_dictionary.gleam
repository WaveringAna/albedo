//// The bytes `packed.compress_transcript` may refer back to: the external term
//// format of made-up transcript rows, which spells the tags, map keys and JSON
//// that real rows repeat.
////
//// Stored frames decode only against these exact bytes. Never edit them. A
//// better dictionary is a new one, under its own version byte in `packed`, and
//// this one stays to read the rows it wrote.

/// External term examples, most common last so the nearest matches cost less.
pub fn bytes() -> BitArray {
  <<
    // A Responses reasoning item.
    131,
    "h\u{2}a\u{1}h\u{2}w\u{6}replayh\u{3}w\u{B}replay_itemw\u{9}responsest\u{0}\u{0}\u{0}\u{4}":utf8,
    "m\u{0}\u{0}\u{0}\u{11}encrypted_contentm\u{0}\u{0}\u{0}\u{7}gAAAAAB":utf8,
    "m\u{0}\u{0}\u{0}\u{2}idm\u{0}\u{0}\u{0}\u{4}rs_0":utf8,
    "m\u{0}\u{0}\u{0}\u{7}summaryl\u{0}\u{0}\u{0}\u{1}t\u{0}\u{0}\u{0}\u{2}":utf8,
    "m\u{0}\u{0}\u{0}\u{4}textm\u{0}\u{0}\u{0}\u{2}**":utf8,
    "m\u{0}\u{0}\u{0}\u{4}typem\u{0}\u{0}\u{0}\u{C}summary_textj":utf8,
    "m\u{0}\u{0}\u{0}\u{4}typem\u{0}\u{0}\u{0}\u{9}reasoning":utf8,
    // A Responses message.
    131,
    "h\u{2}a\u{1}h\u{2}w\u{6}replayh\u{3}w\u{B}replay_itemw\u{9}responsest\u{0}\u{0}\u{0}\u{6}":utf8,
    "m\u{0}\u{0}\u{0}\u{7}contentl\u{0}\u{0}\u{0}\u{1}t\u{0}\u{0}\u{0}\u{4}":utf8,
    "m\u{0}\u{0}\u{0}\u{B}annotationsjm\u{0}\u{0}\u{0}\u{8}logprobsj":utf8,
    "m\u{0}\u{0}\u{0}\u{4}textm\u{0}\u{0}\u{0}\u{0}":utf8,
    "m\u{0}\u{0}\u{0}\u{4}typem\u{0}\u{0}\u{0}\u{B}output_textj":utf8,
    "m\u{0}\u{0}\u{0}\u{2}idm\u{0}\u{0}\u{0}\u{5}msg_0":utf8,
    "m\u{0}\u{0}\u{0}\u{5}phasem\u{0}\u{0}\u{0}\u{A}commentary":utf8,
    "m\u{0}\u{0}\u{0}\u{4}rolem\u{0}\u{0}\u{0}\u{9}assistant":utf8,
    "m\u{0}\u{0}\u{0}\u{6}statusm\u{0}\u{0}\u{0}\u{9}completed":utf8,
    "m\u{0}\u{0}\u{0}\u{4}typem\u{0}\u{0}\u{0}\u{7}message":utf8,
    // A Responses function call.
    131,
    "h\u{2}a\u{1}h\u{2}w\u{6}replayh\u{3}w\u{B}replay_itemw\u{9}responsest\u{0}\u{0}\u{0}\u{6}":utf8,
    "m\u{0}\u{0}\u{0}\u{9}argumentsm\u{0}\u{0}\u{0}\u{B}{\"code\":\"# ":utf8,
    "m\u{0}\u{0}\u{0}\u{7}call_idm\u{0}\u{0}\u{0}\u{5}call_":utf8,
    "m\u{0}\u{0}\u{0}\u{2}idm\u{0}\u{0}\u{0}\u{4}fc_0":utf8,
    "m\u{0}\u{0}\u{0}\u{4}namem\u{0}\u{0}\u{0}\u{6}python":utf8,
    "m\u{0}\u{0}\u{0}\u{6}statusm\u{0}\u{0}\u{0}\u{9}completed":utf8,
    "m\u{0}\u{0}\u{0}\u{4}typem\u{0}\u{0}\u{0}\u{D}function_call":utf8,
    // A Chat Completions message holding only a call.
    131,
    "h\u{2}a\u{1}h\u{2}w\u{6}replayh\u{3}w\u{B}replay_itemw\u{10}chat_completionst\u{0}\u{0}\u{0}\u{3}":utf8,
    "m\u{0}\u{0}\u{0}\u{7}contentw\u{4}nullm\u{0}\u{0}\u{0}\u{4}role":utf8,
    "m\u{0}\u{0}\u{0}\u{9}assistant":utf8,
    "m\u{0}\u{0}\u{0}\u{A}tool_callsl\u{0}\u{0}\u{0}\u{1}t\u{0}\u{0}\u{0}\u{3}":utf8,
    "m\u{0}\u{0}\u{0}\u{8}functiont\u{0}\u{0}\u{0}\u{2}":utf8,
    "m\u{0}\u{0}\u{0}\u{9}argumentsm\u{0}\u{0}\u{0}\u{B}{\"code\":\"# ":utf8,
    "m\u{0}\u{0}\u{0}\u{4}namem\u{0}\u{0}\u{0}\u{6}python":utf8,
    "m\u{0}\u{0}\u{0}\u{2}idm\u{0}\u{0}\u{0}\u{5}call_":utf8,
    "m\u{0}\u{0}\u{0}\u{4}typem\u{0}\u{0}\u{0}\u{8}functionj":utf8,
    // A Claude reply with its native blocks.
    131,
    "h\u{2}a\u{1}h\u{2}w\u{6}replayh\u{3}w\u{B}replay_itemw\u{10}chat_completionst\u{0}\u{0}\u{0}\u{5}":utf8,
    "m\u{0}\u{0}\u{0}\u{7}contentm\u{0}\u{0}\u{0}\u{0}":utf8,
    "m\u{0}\u{0}\u{0}\u{11}reasoning_content":utf8,
    "m\u{0}\u{0}\u{0}\u{F}The user wants ":utf8,
    "m\u{0}\u{0}\u{0}\u{11}reasoning_detailsl\u{0}\u{0}\u{0}\u{1}t\u{0}\u{0}\u{0}\u{3}":utf8,
    "m\u{0}\u{0}\u{0}\u{6}blocksl\u{0}\u{0}\u{0}\u{3}t\u{0}\u{0}\u{0}\u{3}":utf8,
    "m\u{0}\u{0}\u{0}\u{9}signaturem\u{0}\u{0}\u{0}\u{0}":utf8,
    "m\u{0}\u{0}\u{0}\u{8}thinkingm\u{0}\u{0}\u{0}\u{7}Let me ":utf8,
    "m\u{0}\u{0}\u{0}\u{4}type":utf8,
    "m\u{0}\u{0}\u{0}\u{8}thinkingt\u{0}\u{0}\u{0}\u{2}":utf8,
    "m\u{0}\u{0}\u{0}\u{4}textm\u{0}\u{0}\u{0}\u{0}":utf8,
    "m\u{0}\u{0}\u{0}\u{4}type":utf8,
    "m\u{0}\u{0}\u{0}\u{4}textt\u{0}\u{0}\u{0}\u{4}m\u{0}\u{0}\u{0}\u{2}id":utf8,
    "m\u{0}\u{0}\u{0}\u{8}toolu_01":utf8,
    "m\u{0}\u{0}\u{0}\u{5}inputt\u{0}\u{0}\u{0}\u{1}":utf8,
    "m\u{0}\u{0}\u{0}\u{4}codem\u{0}\u{0}\u{0}\u{2}# ":utf8,
    "m\u{0}\u{0}\u{0}\u{4}namem\u{0}\u{0}\u{0}\u{6}python":utf8,
    "m\u{0}\u{0}\u{0}\u{4}typem\u{0}\u{0}\u{0}\u{8}tool_usej":utf8,
    "m\u{0}\u{0}\u{0}\u{5}modelm\u{0}\u{0}\u{0}\u{C}claude-opus-":utf8,
    "m\u{0}\u{0}\u{0}\u{4}typem\u{0}\u{0}\u{0}\u{D}claude.blocksj":utf8,
    "m\u{0}\u{0}\u{0}\u{4}rolem\u{0}\u{0}\u{0}\u{9}assistant":utf8,
    "m\u{0}\u{0}\u{0}\u{A}tool_callsl\u{0}\u{0}\u{0}\u{1}t\u{0}\u{0}\u{0}\u{3}":utf8,
    "m\u{0}\u{0}\u{0}\u{8}functiont\u{0}\u{0}\u{0}\u{2}":utf8,
    "m\u{0}\u{0}\u{0}\u{9}argumentsm\u{0}\u{0}\u{0}\u{B}{\"code\":\"# ":utf8,
    "m\u{0}\u{0}\u{0}\u{4}namem\u{0}\u{0}\u{0}\u{6}python":utf8,
    "m\u{0}\u{0}\u{0}\u{2}idm\u{0}\u{0}\u{0}\u{8}toolu_01":utf8,
    "m\u{0}\u{0}\u{0}\u{4}typem\u{0}\u{0}\u{0}\u{8}functionj":utf8,
    // Assistant text.
    131,
    "h\u{2}a\u{1}h\u{2}w\u{9}assistantm\u{0}\u{0}\u{0}\u{1}I":utf8,
    // User text.
    131,
    "h\u{2}a\u{1}h\u{2}w\u{4}userm\u{0}\u{0}\u{0}\u{0}":utf8,
    // A finished cell's output.
    131,
    "h\u{2}a\u{1}h\u{4}w\u{B}tool_outputm\u{0}\u{0}\u{0}\u{8}toolu_01":utf8,
    "m\u{0}\u{0}\u{0}]{\"cell_id\":\"/toolu_01\",\"status\":\"ok\",\"duration\":0.0,\"output\":\"\",\"value\":\"\",\"truncated\":false}j":utf8,
  >>
}
