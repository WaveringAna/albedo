UPDATE transfers SET state=@next_state,updated_at=@updated_at WHERE id=@id AND role=@role AND state=@expected_state
