-- A deleted session's ended moves name the host and home it went to; a
-- running move keeps its row for its driver.
DELETE FROM move_occurrences WHERE move IN (SELECT id FROM moves WHERE session=@session AND state IN ('active','failed'))
