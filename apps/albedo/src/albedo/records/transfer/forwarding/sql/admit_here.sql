-- albedo: binds letter_id:TEXT, recipient:TEXT, sender:TEXT
SELECT CAST((SELECT count(*) FROM mail WHERE id=@letter_id) AS INTEGER) AS known!, (SELECT stage FROM sessions WHERE id=@recipient) AS stage?, CAST((SELECT moved IS NOT NULL FROM sessions WHERE id=@recipient) AS INTEGER) AS moved?, CAST((SELECT count(*) FROM sessions WHERE id=@sender) AS INTEGER) AS local!
