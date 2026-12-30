INSERT OR IGNORE INTO transcript_bodies(id,payload)
SELECT seq, payload FROM transcript WHERE seq=@original AND payload_id IS NULL;
