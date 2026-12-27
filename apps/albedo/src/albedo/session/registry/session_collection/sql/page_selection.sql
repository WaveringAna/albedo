-- returns: PageSelectionRow
-- albedo: binds ids:TEXT
SELECT session AS session!, kind AS kind!, candidate AS candidate!, CAST(enabled AS INTEGER) AS enabled!
FROM (
  SELECT s.session, s.kind, s.candidate, s.enabled, 0 AS legacy
  FROM session_selection s
  JOIN json_each(@ids) wanted ON wanted.value = s.session
  UNION ALL
  SELECT e.session, 'extensions', e.name, e.enabled, 1 AS legacy
  FROM session_extensions e
  JOIN json_each(@ids) wanted ON wanted.value = e.session
)
ORDER BY legacy ASC;
