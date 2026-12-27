-- albedo: write-template
-- albedo: example assignments: known_instructions = NULL
-- albedo: example columns: known_instructions
-- albedo: slots assignments, columns
-- albedo: binds after:TEXT, through:TEXT
UPDATE sessions
SET {{assignments}}
WHERE id > @after AND id <= @through
  AND COALESCE({{columns}}, NULL) IS NOT NULL;
