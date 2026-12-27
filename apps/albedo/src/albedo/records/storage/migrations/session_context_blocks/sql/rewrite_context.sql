UPDATE session_prompts SET context=@context
WHERE session=@session AND kind=@kind;
