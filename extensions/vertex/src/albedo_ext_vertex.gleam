//// The vertex extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_vertex/extension as vertex
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  vertex.extension()
}
