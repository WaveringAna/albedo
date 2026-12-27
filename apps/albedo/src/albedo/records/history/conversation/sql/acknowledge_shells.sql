SELECT c.id,t.payload FROM shell_commands c JOIN transcript t ON t.seq=c.history_seq AND t.session=c.session WHERE c.session=? AND c.delivery='pending' AND c.history_seq>0 AND c.status!='running'
