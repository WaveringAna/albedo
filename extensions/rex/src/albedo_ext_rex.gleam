import albedo_sdk/extension
import albedo_sdk/host
import gleam/dynamic
import gleam/json

pub fn extension() -> extension.Extension {
  extension.Extension(
    ..extension.python_module(
      "rex",
      "Point rex commands at the pane that has the session open.",
      "rex",
      "",
      ["run"],
    ),
    plugins: [
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          python_modules: ["rex"],
          routes: [#("rex", route)],
        ),
      ),
    ],
  )
}

/// Tells the kernel which session's pane to look for.
fn route(
  context: host.Context,
  method: String,
  _arguments: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "rex.session" -> Ok(json.string(context.session))
    _ -> Error(#("invalid", "unknown rex operation"))
  }
}
