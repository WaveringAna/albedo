UPDATE provider_requests SET seq=NULL WHERE session=@session AND seq>=CAST(@cut AS INTEGER)
