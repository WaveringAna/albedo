//// The work extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_work/extension as work
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  work.extension()
}
