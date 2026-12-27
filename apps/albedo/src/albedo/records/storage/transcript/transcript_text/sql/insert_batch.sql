INSERT INTO transcript_text(rowid, text)
SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]')
FROM json_each(@entries)
ORDER BY key
