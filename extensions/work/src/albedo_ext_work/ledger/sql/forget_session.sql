WITH gone AS MATERIALIZED (
 SELECT id FROM work WHERE session=@session
 AND NOT EXISTS (SELECT 1 FROM work_sessions WHERE work_id=work.id)
)
UPDATE work SET
 parent=CASE WHEN parent IN gone THEN NULL ELSE parent END,
 session=CASE WHEN session=@session THEN (
   SELECT session FROM work_sessions WHERE work_id=work.id ORDER BY position LIMIT 1
 ) ELSE session END,
 run=CASE WHEN session=@session THEN NULL ELSE run END,
 revision=revision+1,
 updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now')
WHERE (parent IN gone OR session=@session
 OR id IN (SELECT work_id FROM work_sessions WHERE session=@session))
AND id NOT IN gone
