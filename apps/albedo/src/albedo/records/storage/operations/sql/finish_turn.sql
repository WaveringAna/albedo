UPDATE input_turns SET state=@state,ended_at=@ended_at,outcome_code=@outcome_code,outcome_detail=@outcome_detail
WHERE id=@id AND state='running';
