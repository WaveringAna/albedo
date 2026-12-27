SELECT bytes AS bytes! FROM transfers WHERE role=@role AND state IN (@staging,@ready)
