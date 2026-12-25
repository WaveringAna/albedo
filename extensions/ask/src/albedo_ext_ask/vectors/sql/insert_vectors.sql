-- `vectors` is a JSON list of a hash and a vector each, in hexadecimal. One
-- statement for them all holds the writer far shorter than one for each.
INSERT INTO ask_vectors(hash, vector)
SELECT unhex(value->>0), unhex(value->>1) FROM json_each(@vectors) WHERE true
ON CONFLICT(hash) DO NOTHING
