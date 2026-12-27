INSERT OR IGNORE INTO session_profiles(session,provider) SELECT session,provider FROM transcript WHERE provider IS NOT NULL GROUP BY session,provider;
