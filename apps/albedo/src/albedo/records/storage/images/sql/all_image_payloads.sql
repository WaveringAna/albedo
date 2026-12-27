SELECT payload FROM transcript
WHERE instr(payload,CAST('stored_data' AS BLOB))>0 UNION ALL SELECT context FROM session_prompts
WHERE kind='pinned';
