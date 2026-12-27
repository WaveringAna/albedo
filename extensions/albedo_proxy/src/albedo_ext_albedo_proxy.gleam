//// The albedo-proxy extension's top module. The extension registry
//// (`albedo/assembly/composition/extensions`) imports only this module.

import albedo_ext_albedo_proxy/extension as albedo_proxy
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  albedo_proxy.extension()
}
