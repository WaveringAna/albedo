-- albedo: columns offset:INTEGER
SELECT MAX(
  COALESCE((SELECT seq FROM sqlite_sequence WHERE name = @table_name), 0),
  COALESCE((SELECT MAX(rowid) FROM /* albedo: identifier */ transcript /* albedo: end identifier */), 0)
);
