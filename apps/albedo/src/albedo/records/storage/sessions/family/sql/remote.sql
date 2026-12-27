SELECT member,relation,name,peer,host FROM family_remote WHERE session=?1 AND (member=?2 OR (?2='parent' AND relation='parent') OR name=?2) LIMIT 1
