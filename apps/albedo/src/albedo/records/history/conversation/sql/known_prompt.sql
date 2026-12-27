SELECT instructions AS instructions!, context AS context!, tools AS tools! FROM session_prompts WHERE session=? AND kind='known'
