//// The persistent_agent extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_persistent_agent/extension as persistent_agent
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  persistent_agent.extension()
}
