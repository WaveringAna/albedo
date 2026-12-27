SELECT DISTINCT target AS target! FROM moves WHERE state IN (@checklist,@active)
