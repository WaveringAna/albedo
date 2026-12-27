-- returns: FamilyMemberRow
SELECT session AS session!,parent AS parent!,name,depth,CAST(closed_at IS NOT NULL AS INTEGER) AS closed! FROM session_family WHERE parent=@parent ORDER BY created_at
