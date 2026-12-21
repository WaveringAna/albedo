//// the registry imports only this module

import albedo_ext_nexus/extension as nexus
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  nexus.extension()
}
