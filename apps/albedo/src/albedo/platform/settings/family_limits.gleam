//// The `subagents` section of extensions.json: how far a session family may
//// grow. `family.link_in` enforces the limits.

import albedo_sdk/settings
import gleam/dynamic/decode

/// How far a family may grow: how many open children one parent may have,
/// and how many generations below a root.
pub type Limits {
  Limits(children: settings.Limit, depth: settings.Limit)
}

fn children_setting() -> settings.Setting(settings.Limit) {
  settings.limit(
    "maxOpenChildren",
    "open children",
    "Children one session may have open at once; closing one frees its place. -1 takes the cap away.",
    settings.Limited(12),
    1,
    1000,
  )
}

fn depth_setting() -> settings.Setting(settings.Limit) {
  settings.limit(
    "maxDepth",
    "nesting depth",
    "Generations of agents below a root session; its children are depth 1. Any agent can mail any session by id, so depth is never needed just to reach someone. -1 lets agents nest without end.",
    settings.Limited(3),
    1,
    1000,
  )
}

/// The `subagents` section, which the daemon declares itself: the limits
/// hold for every child, however it is created.
pub fn section() -> settings.Section(Limits) {
  settings.section(
    "subagents",
    "subagents",
    settings.Agents,
    [settings.field(children_setting()), settings.field(depth_setting())],
    {
      use children <- settings.value(children_setting())
      use depth <- settings.value(depth_setting())
      decode.success(Limits(children, depth))
    },
    Ok,
  )
}

/// The saved limits, read for every new child so a change applies to the
/// next one.
pub fn load() -> Result(Limits, String) {
  settings.load_section(section())
}
