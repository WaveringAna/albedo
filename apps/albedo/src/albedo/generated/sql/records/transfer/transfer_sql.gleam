/// Generated from src/albedo/records/transfer/transfer/sql/family_scope.sql
pub const family_scope =
  "session IN (SELECT id FROM transfer_scope) AND parent IN (SELECT id FROM transfer_scope)"

/// Generated from src/albedo/records/transfer/transfer/sql/id_scope.sql
pub const id_scope = "id IN (SELECT id FROM transfer_scope)"

/// Generated from src/albedo/records/transfer/transfer/sql/image_scope.sql
pub const image_scope =
  "EXISTS (SELECT 1 FROM transcript t WHERE t.session IN (SELECT id FROM transfer_scope) AND instr(t.payload,CAST('stored_data' AS BLOB))>0 AND instr(t.payload,CAST(images.hash AS BLOB))>0) OR EXISTS (SELECT 1 FROM session_prompts p WHERE p.session IN (SELECT id FROM transfer_scope) AND p.kind='pinned' AND instr(p.context,CAST(images.hash AS BLOB))>0) OR hash IN (SELECT hash FROM transfer_images)"

/// Generated from src/albedo/records/transfer/transfer/sql/recipient_scope.sql
pub const recipient_scope = "recipient IN (SELECT id FROM transfer_scope)"

/// Generated from src/albedo/records/transfer/transfer/sql/session_id_scope.sql
pub const session_id_scope = "session_id IN (SELECT id FROM transfer_scope)"

/// Generated from src/albedo/records/transfer/transfer/sql/target_scope.sql
pub const target_scope = "target IN (SELECT id FROM transfer_scope)"
