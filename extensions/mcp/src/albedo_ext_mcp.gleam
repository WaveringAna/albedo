//// The mcp extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_mcp/extension as mcp
import albedo_sdk/extension

pub fn configured_extension() -> extension.Extension {
  mcp.configured_extension()
}

pub fn editor_extension() -> extension.Extension {
  mcp.editor_extension()
}
