import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/records/storage/migrations/usage_hours/sql/backfill_totals.sql
pub fn backfill_totals(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO usage_hours SELECT finished_ms/3600000*3600000,profile,provider,COALESCE(account,''),model,kind,COUNT(*),SUM(outcome<>'ok'),COALESCE(SUM(input_tokens),0),COALESCE(SUM(cached_input_tokens),0),COALESCE(SUM(cache_creation_tokens),0),COALESCE(SUM(output_tokens),0),COALESCE(SUM(reasoning_tokens),0) FROM provider_requests WHERE session IN (SELECT id FROM sessions WHERE stage<>'importing') GROUP BY 1,2,3,4,5,6",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/storage/migrations/usage_hours/sql/has_trigger.sql
pub fn has_trigger(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS( SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = 'provider_requests_usage' ) AS INTEGER) AS installed",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/migrations/usage_hours/sql/maintain_usage_hours.sql
pub fn maintain_usage_hours(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/usage_hours/sql/maintain_usage_hours.sql",
      "CREATE TRIGGER IF NOT EXISTS provider_requests_usage AFTER INSERT ON provider_requests WHEN (SELECT stage FROM sessions WHERE id=NEW.session)<>'importing' BEGIN INSERT INTO usage_hours(hour_ms,profile,provider,account,model,kind,calls,errors,input_tokens,cached_input_tokens,cache_creation_tokens,output_tokens,reasoning_tokens) VALUES(NEW.finished_ms/3600000*3600000,NEW.profile,NEW.provider,COALESCE(NEW.account,''),NEW.model,NEW.kind,1,NEW.outcome<>'ok',COALESCE(NEW.input_tokens,0),COALESCE(NEW.cached_input_tokens,0),COALESCE(NEW.cache_creation_tokens,0),COALESCE(NEW.output_tokens,0),COALESCE(NEW.reasoning_tokens,0)) ON CONFLICT(hour_ms,profile,provider,account,model,kind) DO UPDATE SET calls=calls+1,errors=errors+excluded.errors,input_tokens=input_tokens+excluded.input_tokens,cached_input_tokens=cached_input_tokens+excluded.cached_input_tokens,cache_creation_tokens=cache_creation_tokens+excluded.cache_creation_tokens,output_tokens=output_tokens+excluded.output_tokens,reasoning_tokens=reasoning_tokens+excluded.reasoning_tokens; END;",
    ),
    on: db,
  )
}
