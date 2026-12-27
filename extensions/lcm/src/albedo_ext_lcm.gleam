//// The lcm extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_lcm/extension as lcm
import albedo_ext_lcm/memory as lcm_memory
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  lcm.extension()
}

pub fn memory_extension() -> extension.Extension {
  lcm_memory.extension()
}
