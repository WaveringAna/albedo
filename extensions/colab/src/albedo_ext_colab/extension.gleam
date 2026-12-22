//// Google Colab extension: GPU/TPU instance management and remote execution.

import albedo_ext_colab/accounts
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/google_oauth
import albedo_sdk/host
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/oauth
import albedo_sdk/settings
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/option
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "colab",
    "Google Colab GPU runtimes and remote execution",
    ["remote"],
    [
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions:,
          python_modules: ["colab"],
          routes: [#("colab", route)],
        ),
      ),
      extension.LoginPlugin(login()),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

const instructions =
  "vm = await colab.launch(gpu=\"T4\", mem=\"standard\") (or gpu=\"L4\"/\"A100\", mem=\"high\")"
  <> " provisions a Google Colab GPU/TPU runtime; await colab.instances() lists active runtimes"
  <> " as ColabInstance records, and await colab.status() returns a ColabStatus: whether"
  <> " credentials work, the account email, and those instances."
  <> " rem = await colab.connect(vm) (or await vm.connect()) returns what remote.connect() does,"
  <> " for the VM in /content over Colab's ssh proxy; it needs an ssh public key in ~/.ssh or"
  <> " ssh_key=. ColabSshSessionError (a ColabError, status=429) means the runtime's single ssh"
  <> " session is still held server-side; retrying does not release it. HTTP works independently:"
  <> " await colab.runtime_status(vm) checks Jupyter liveness; await colab.contents(vm, path)"
  <> " lists a directory (content=False gives metadata); await colab.read(vm, path) reads text;"
  <> " await colab.pull(vm, remote, local, resume=True) streams a file to disk in 1 MiB chunks."
  <> " Paths are relative to Jupyter's root, not /content; resume assumes unchanged content."
  <> " stop()/unassign resets ssh and stops and releases the VM; use HTTP to recover files first."
  <> " Call await vm.stop() (or await colab.stop(vm)) when done"
  <> " to release the runtime and preserve compute units. Failures raise ColabError."

/// The kernel's `colab` binding: `colab.account` is the signed-in account's
/// access token and email, refreshed here so the kernel never reads creds.json.
fn route(
  _context: host.Context,
  method: String,
  _args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "colab.route" ->
      network.resolve(network.Colab)
      |> result.map(network.encode)
      |> result.map_error(fn(message) { #("colab", message) })
    "colab.account" ->
      network_context.routed(network.Colab, fn() {
        accounts.signed_in(settings.home())
      })
      |> result.map(fn(account) {
        json.object([
          #("access", json.string(account.0)),
          #("email", json.string(account.1)),
        ])
      })
      |> result.map_error(fn(message) { #("colab", message) })
    _ -> Error(#("colab", "unknown colab operation"))
  }
}

fn login() -> oauth.Login {
  oauth.Login(
    "colab",
    "Google Colab",
    "Google Colab GPU runtimes",
    oauth.Service,
    "google-colab",
    oauth.Callback("127.0.0.1", 51_122, "/oauth-callback", [0]),
    fn(grant) {
      oauth.authorize_url("https://accounts.google.com/o/oauth2/v2/auth", [
        #("client_id", accounts.app().client_id),
        #("response_type", "code"),
        #("redirect_uri", grant.redirect),
        #("scope", string.join(scopes, " ")),
        #("state", grant.state),
        #("access_type", "offline"),
        #("prompt", "consent"),
      ])
      |> Ok
    },
    fn(grant, code, progress) { exchange(code, grant.redirect, progress) },
    account,
    option.None,
    option.None,
  )
}

const scopes = [
  "openid",
  "https://www.googleapis.com/auth/userinfo.email",
  "https://www.googleapis.com/auth/userinfo.profile",
  "https://www.googleapis.com/auth/colaboratory",
  "https://www.googleapis.com/auth/cloud-platform",
]

fn exchange(
  code: String,
  redirect: String,
  progress: fn(String) -> Nil,
) -> Result(Dict(String, Dynamic), String) {
  use tokens <- result.map(google_oauth.exchange(accounts.app(), code, redirect))
  progress("getting user info")
  let email =
    google_oauth.email(
      "https://www.googleapis.com/oauth2/v1/userinfo?alt=json",
      tokens.access,
    )
  let fields = [
    #("type", dynamic.string("oauth")),
    #("access", dynamic.string(tokens.access)),
    #("refresh", dynamic.string(tokens.refresh)),
    #("expires", dynamic.int(option.unwrap(tokens.expires, 0))),
  ]
  dict.from_list(case email {
    "" -> fields
    email -> [#("email", dynamic.string(email)), ..fields]
  })
}

fn account(credential: Dynamic) -> oauth.Account {
  case decode.run(credential, decode.dict(decode.dynamic, decode.dynamic)) {
    Error(_) -> oauth.account("colab", "colab", "", False)
    Ok(_) -> {
      let email = case credentials.text(credential, "email") {
        "" -> "google-colab account"
        email -> email
      }
      oauth.Account(
        ..oauth.account(email, email, "", oauth.selected(credential)),
        email: oauth.reported(credential, "email"),
      )
    }
  }
}
