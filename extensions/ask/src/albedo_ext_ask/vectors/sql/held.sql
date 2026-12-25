SELECT hash FROM ask_vectors
WHERE hash IN (SELECT unhex(value) FROM json_each(@hashes))
