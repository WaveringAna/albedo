-- albedo: columns channel_id:TEXT, author_id:TEXT?, named:INTEGER
SELECT m.channel_id AS channel_id,
       m.author_id AS author_id,
       CASE WHEN c.guild_name IS NULL AND c.channel_name IS NULL THEN 0 ELSE 1 END AS named
FROM discord_message_refs AS m
JOIN discord_bots AS b ON b.id = m.bot
LEFT JOIN discord_channel_refs AS c ON c.bot = m.bot AND c.channel_id = m.channel_id
WHERE m.bot = @bot
  AND m.author_id IS NOT NULL
  AND (b.user_id IS NULL OR m.author_id != b.user_id)
  AND (b.application_id IS NULL OR m.author_id != b.application_id)
  AND (
    m.author_id = b.owner_id
    OR EXISTS (
      SELECT 1 FROM discord_allowed AS a
      WHERE a.bot = m.bot AND a.user_id = m.author_id
    )
    OR EXISTS (
      SELECT 1 FROM discord_instructors AS i
      WHERE i.bot = m.bot AND i.user_id = m.author_id
    )
  )
ORDER BY length(m.message_id) DESC, m.message_id DESC
LIMIT 1
