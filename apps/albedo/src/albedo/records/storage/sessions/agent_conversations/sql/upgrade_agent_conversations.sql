-- albedo: add-columns
ALTER TABLE agent_conversations ADD COLUMN through INTEGER;
ALTER TABLE agent_conversations ADD COLUMN used INTEGER;
ALTER TABLE agent_conversations ADD COLUMN size INTEGER;
