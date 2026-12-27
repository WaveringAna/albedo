SELECT r.sender AS sender!,m.sender_name,r.peer,r.host FROM mail m JOIN mail_remote r ON r.letter=m.id WHERE m.recipient=@recipient AND r.sender=@sender LIMIT 1
