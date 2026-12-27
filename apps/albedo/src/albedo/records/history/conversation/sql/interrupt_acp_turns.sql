UPDATE sessions SET stage=@interrupted WHERE acp=1 AND stage IN (@model,@tool)
