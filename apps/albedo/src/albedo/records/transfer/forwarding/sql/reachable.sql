UPDATE mail_peers SET unreachable_since=NULL,last_error=NULL WHERE peer=? AND unreachable_since IS NOT NULL
