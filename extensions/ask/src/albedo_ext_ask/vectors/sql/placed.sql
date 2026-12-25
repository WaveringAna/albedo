-- albedo: columns records:BLOB?, count:INTEGER, last:TEXT?
-- albedo: binds page:INTEGER, seq:INTEGER, line:INTEGER
-- returns: PlacedRow
-- A page of places and vectors run together in one value. Reading a long
-- session a row at a time takes far longer than comparing its vectors.
SELECT CAST(group_concat(place || vector, '') AS BLOB) AS records,
  count(*) AS count, max(place) AS last
FROM (
  SELECT printf('%016d%08d', ask_places.seq, ask_places.line) AS place,
    ask_vectors.vector
  FROM ask_places JOIN ask_vectors ON ask_vectors.id=ask_places.vector_id
  WHERE ask_places.ask_session=@ask_session
    AND (ask_places.seq, ask_places.line) > (@seq, @line)
  ORDER BY ask_places.seq, ask_places.line LIMIT @page
)
