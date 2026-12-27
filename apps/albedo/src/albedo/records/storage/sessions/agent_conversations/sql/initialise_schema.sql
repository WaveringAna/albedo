-- albedo: script
CREATE TABLE IF NOT EXISTS agent_conversations(
  session TEXT PRIMARY KEY NOT NULL REFERENCES sessions(id),
  profile TEXT NOT NULL,
  conversation TEXT NOT NULL,
  token TEXT NOT NULL
);
