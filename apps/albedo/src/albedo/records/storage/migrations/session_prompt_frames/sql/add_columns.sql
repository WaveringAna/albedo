-- albedo: add-columns
ALTER TABLE session_prompts ADD COLUMN instructions_packed BLOB;
ALTER TABLE session_prompts ADD COLUMN context_packed BLOB;
