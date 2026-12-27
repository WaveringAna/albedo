-- albedo: add-columns
ALTER TABLE input_turns ADD COLUMN outcome_code TEXT;
ALTER TABLE input_turns ADD COLUMN outcome_detail TEXT;
