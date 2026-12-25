//// Core learns that a profile is an agent's from its extension's
//// `AgentPlugin`. A reader that answered for the wrong extension would run
//// an ordinary provider profile as an agent, or the reverse.

import albedo_model as types
import albedo_sdk/extension.{AgentLaunch}
import albedo_sdk/profiles
import gleam/option.{None, Some}

fn launcher(name: String) -> extension.Extension {
  extension.Extension(
    name,
    "an agent fixture",
    [],
    [
      extension.AgentPlugin(fn(profile) {
        Ok(AgentLaunch(
          executable: "/bin/" <> profile.name,
          arguments: [],
          environment: [],
          mode: None,
          flavor: profiles.GenericAgent,
        ))
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

pub fn only_the_named_extensions_agent_plugin_answers_test() -> Nil {
  let plain =
    extension.Extension(..launcher("plain"), plugins: [
      extension.PythonPreloadPlugin([]),
    ])
  let extensions = [plain, launcher("agents")]
  let profile =
    profiles.Provider(
      "mine",
      "agents",
      "model",
      types.Responses,
      None,
      None,
      None,
      None,
      None,
      None,
      True,
    )
  let assert Some(launch) = extension.agent_launch(extensions, "agents")
  let assert Ok(AgentLaunch(executable: "/bin/mine", ..)) = launch(profile)
  assert option.is_none(extension.agent_launch(extensions, "plain"))
  assert option.is_none(extension.agent_launch([plain], "agents"))
}
