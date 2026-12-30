-- returns: TranscriptRow
SELECT seq,payload,row_kind,calls_indexed FROM transcript WHERE session=@session AND seq=@position AND row_class='user'
