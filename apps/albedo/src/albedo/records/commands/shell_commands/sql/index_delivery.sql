-- albedo: script
CREATE INDEX IF NOT EXISTS shell_commands_delivery ON shell_commands(session,delivery,history_seq)
