UPDATE sessions SET opens=opens+1 WHERE id=? RETURNING opens
