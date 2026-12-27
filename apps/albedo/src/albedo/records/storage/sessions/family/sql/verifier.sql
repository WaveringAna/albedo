SELECT COALESCE(s.desired_workspace,s.cwd),f.verifier FROM session_family f JOIN sessions s ON s.id=f.session WHERE f.session=? AND f.verifier<>''
