SELECT DISTINCT recipient FROM mail
WHERE sender=@sender AND kind IN ('task','request') AND delivered_at IS NOT NULL;
