import albedo_ext_personas/generated/sql/ledger_sql
import albedo_ext_personas/ledger
import albedo_ext_personas/loader
import albedo_ext_personas/service
import albedo_ext_personas/transfer
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/service as http_service

pub const uses = [capability.Invalidate]

pub fn extension() -> extension.Extension {
  extension.Extension(
    "personas",
    "Explicitly imported immutable agent personas.",
    [],
    [
      extension.TransferPlugin(transfer.adapter()),
      extension.FollowPlugin(ledger.follow),
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions: "Use `await personas.list()` for bounded imported-persona metadata. `await personas.load(id)` resolves the named entry now and returns a `prompts.PromptSet` with its resolved instructions, optional compaction policy, and descriptive provenance. It does not select a model, effort, or assistant identity.",
          python_modules: ["personas"],
          routes: [
            #("personas", fn(context: host.Context, method, args) {
              loader.personas(context, method, args)
            }),
          ],
        ),
      ),
      extension.ServicePlugin(http_service.routes(1_200_000, service.routes())),
    ],
    extension.schema_initialise(ledger_sql.initialise_schema),
    tables: ledger.tables,
    uses: uses,
  )
}
