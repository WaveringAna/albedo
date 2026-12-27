//// The opencode_zen extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_opencode_zen/extension as opencode_zen
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  opencode_zen.extension()
}
