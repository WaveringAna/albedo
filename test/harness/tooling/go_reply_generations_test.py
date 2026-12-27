"""The generation check refuses a Workspace counter shared by two reply types.

A session listing and a session creation once shared `SessionGen`, so any list
refresh dropped the reply that would have opened a new session.
"""

from checks.go_reply_generations import main, violations

LISTING = """
func (m *Workspace) handleListed(msg listedMsg) tea.Cmd {
	if msg.Gen != m.SessionGen {
		return nil
	}
	return nil
}
"""

CREATION = """
func (w *Workspace) handleCreated(msg createdMsg) tea.Cmd {
	if %s && w.pending == nil {
		return nil
	}
	return nil
}
"""

SWITCH = """
func (m *Workspace) handle(msg tea.Msg) (tea.Cmd, bool) {
	switch msg := msg.(type) {
	case listedMsg:
		switch msg.Kind {
		case kindA:
		}
		if msg.Gen != m.SessionGen {
			return nil, true
		}
	case %s:
		if msg.Gen == m.SessionGen {
			return nil, true
		}
	}
	return nil, false
}
"""


def test_refuses_a_counter_shared_across_files() -> None:
    for fence in ("msg.Gen != w.SessionGen", "w.SessionGen == msg.Gen"):
        found = violations({"a.go": LISTING, "b.go": CREATION % fence})
        assert len(found) == 1
        assert "listedMsg (a.go:3)" in found[0]
        assert "createdMsg (b.go:3)" in found[0]


def test_refuses_a_counter_shared_by_cases_of_one_switch() -> None:
    found = violations({"a.go": SWITCH % "createdMsg"})
    assert len(found) == 1
    assert "SessionGen fences more than one reply type" in found[0]


def test_reports_a_fence_whose_message_type_it_cannot_read() -> None:
    found = violations({"a.go": SWITCH % "createdMsg, otherMsg"})
    assert len(found) == 1
    assert "cannot tell which reply type" in found[0]


def test_accepts_one_reply_type_per_counter() -> None:
    assert not violations({"a.go": LISTING, "b.go": CREATION % "msg.Gen != w.NewGen"})
    assert not violations({"a.go": SWITCH % "listedMsg"})
    part = LISTING.replace("m.SessionGen", "m.greeting.gen")
    assert not violations({"a.go": part, "b.go": part.replace("listedMsg", "pollMsg")})


def test_the_terminal_client_passes() -> None:
    assert main([]) == 0
