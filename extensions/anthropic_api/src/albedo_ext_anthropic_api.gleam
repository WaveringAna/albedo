//// The anthropic_api extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_anthropic_api/extension as anthropic_api
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  anthropic_api.extension()
}
