//// The snapcompact extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_snapcompact/extension as snapcompact
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  snapcompact.extension()
}

pub fn memory() -> extension.Extension {
  snapcompact.memory()
}
