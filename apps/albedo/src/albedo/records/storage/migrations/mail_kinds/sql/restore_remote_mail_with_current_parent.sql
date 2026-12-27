-- albedo: script
-- albedo: requires table mail_remote_legacy_parent
INSERT INTO mail_remote(letter,sender,peer,host)
SELECT letter,sender,peer,host FROM mail_remote_legacy_parent;
-- albedo: requires table mail_remote_legacy_parent
DROP TABLE mail_remote_legacy_parent;
