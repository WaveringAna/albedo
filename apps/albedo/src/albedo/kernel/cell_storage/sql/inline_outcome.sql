SELECT payload AS payload! FROM cells
WHERE id=@id AND session=@session AND payload IS NOT NULL AND output_hash IS NULL
