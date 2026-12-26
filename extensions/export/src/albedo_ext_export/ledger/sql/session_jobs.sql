-- returns: JobRow
SELECT id AS id!,session,scope,state,created_at,updated_at,first,upper,request_upper,findings,categories,omissions,archive_bytes,archive_sha256,rules_version,failure,disk_needed,disk_free,revision,lines,progress_done,progress_total FROM export_jobs WHERE session=@session ORDER BY created_at DESC,id DESC LIMIT @limit OFFSET @offset
