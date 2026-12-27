//// The github_copilot extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_github_copilot/extension as github_copilot
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  github_copilot.extension()
}
