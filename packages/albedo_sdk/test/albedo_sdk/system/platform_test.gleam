import albedo_env
import albedo_sdk/extension
import albedo_sdk/platform
import gleam/option.{None, Some}

pub fn from_os_maps_known_and_unknown_families_test() -> Nil {
  assert platform.from_os(albedo_env.Unix("darwin")) == Some(platform.MacOS)
  assert platform.from_os(albedo_env.Unix("linux")) == Some(platform.Linux)
  assert platform.from_os(albedo_env.Unix("freebsd")) == None
  assert platform.from_os(albedo_env.Win32("nt")) == None
}

pub fn supports_platform_respects_declared_constraints_test() -> Nil {
  let base =
    extension.Extension(
      name: "demo",
      description: "demo",
      requires: [],
      plugins: [],
      initialise: extension.no_initialise,
      tables: [],
      uses: [],
    )
  assert extension.supports_platform(base, Some(platform.MacOS))
  assert extension.supports_platform(base, Some(platform.Linux))
  assert extension.supports_platform(base, None)

  let mac_only =
    extension.Extension(..base, plugins: [
      extension.PlatformPlugin([platform.MacOS]),
    ])
  assert extension.supports_platform(mac_only, Some(platform.MacOS))
  assert !extension.supports_platform(mac_only, Some(platform.Linux))
  assert !extension.supports_platform(mac_only, None)

  let intersected =
    extension.Extension(..base, plugins: [
      extension.PlatformPlugin([platform.MacOS, platform.Linux]),
      extension.PlatformPlugin([platform.Linux]),
    ])
  assert !extension.supports_platform(intersected, Some(platform.MacOS))
  assert extension.supports_platform(intersected, Some(platform.Linux))
}
