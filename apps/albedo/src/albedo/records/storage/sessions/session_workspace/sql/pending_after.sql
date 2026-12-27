-- returns: MemberRow
SELECT id AS id! FROM sessions
WHERE workspace_move_id = @move_id AND desired_workspace IS NOT NULL AND id > @after_id
ORDER BY id LIMIT @page_size
