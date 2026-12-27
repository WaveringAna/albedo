INSERT INTO mail_peers(peer,host,collected_at) VALUES(?,?,?) ON CONFLICT(peer) DO UPDATE SET host=excluded.host,collected_at=excluded.collected_at
