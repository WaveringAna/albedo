INSERT INTO session_profile_renames(session,from_name,to_name,through_seq) SELECT session,?,?,(SELECT COALESCE(MAX(seq),0) FROM transcript) FROM session_profiles WHERE provider=?
