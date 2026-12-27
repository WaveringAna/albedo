UPDATE sessions SET stage=@interrupted WHERE id=@session AND stage IN (@model,@tool)
