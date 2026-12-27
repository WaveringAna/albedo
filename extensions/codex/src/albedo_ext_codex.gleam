//// The codex extension's top module. It exports the constructors the
//// extension registry (`albedo/assembly/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_codex/extension as codex
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  codex.extension()
}
