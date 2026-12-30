UPDATE cells SET payload=@payload, output_seq=@seq, output_hash=@hash
WHERE id=@id AND session=@session AND output_hash IS NULL
