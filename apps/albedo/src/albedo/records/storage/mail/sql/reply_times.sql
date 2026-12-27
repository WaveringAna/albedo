SELECT
  CAST((SELECT MAX(delivered_at) FROM mail
    WHERE recipient = @child AND sender = @parent
      AND kind IN ('task', 'request')) AS INTEGER) AS asked?,
  CAST((SELECT MAX(created_at) FROM mail WHERE recipient = @parent AND sender = @child) AS INTEGER) AS answered?;
