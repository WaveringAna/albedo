//// The opencode_go extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_opencode_go/extension as opencode_go
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  opencode_go.extension()
}
