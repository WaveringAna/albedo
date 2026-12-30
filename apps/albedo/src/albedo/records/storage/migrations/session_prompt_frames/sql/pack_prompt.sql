UPDATE session_prompts
SET instructions=@instructions, instructions_packed=@instructions_packed,
  context=@context, context_packed=@context_packed
WHERE session=@session AND kind=@kind;
