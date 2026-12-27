SELECT id AS id!, session, target, state, reason, error_code, error_detail,
       bytes_done, bytes_total, target_session, target_home, lost, bindings, profiles
FROM moves WHERE id = @id;
