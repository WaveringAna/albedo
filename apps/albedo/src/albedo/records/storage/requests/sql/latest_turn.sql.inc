FROM provider_requests
WHERE session = @session AND kind = 'turn' AND outcome = 'ok' AND seq IS NOT NULL
ORDER BY id DESC LIMIT 1
