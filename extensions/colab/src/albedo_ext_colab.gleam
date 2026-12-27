//// The colab extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_colab/extension as colab
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  colab.extension()
}
