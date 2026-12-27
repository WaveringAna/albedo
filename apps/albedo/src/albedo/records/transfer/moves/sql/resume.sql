SELECT id AS id! FROM moves WHERE state NOT IN (@checklist,@active,@failed)
