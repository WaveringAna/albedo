-- albedo: binds page:INTEGER
DELETE FROM ask_places WHERE ask_session=@ask_session AND seq<=(
  SELECT max(seq) FROM (
    SELECT seq FROM ask_places WHERE ask_session=@ask_session ORDER BY seq LIMIT @page
  )
) RETURNING seq
