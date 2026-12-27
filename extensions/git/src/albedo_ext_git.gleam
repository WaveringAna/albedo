//// The git extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_git/extension as git
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  git.extension()
}
