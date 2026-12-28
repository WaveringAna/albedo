//// The local operator checks this before sending the first text.

import albedo_ext_photon/config
import albedo_ext_photon/manager
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/service
import albedo_wire/photon as wire
import albedo_wire_router as router
import gleam/option.{None, Some}
import gleam/result

pub fn plugin(gateway: manager.Manager) -> extension.Started {
  extension.StartedService(
    service.json(0, fn(_, path, req) {
      use _ <- result.try(api.parameters(req, []))
      case api.route("photon", req.method, path) {
        Ok(router.GetPhotonStatus) ->
          Ok(api.reply(200, wire.encode_photon_status(current_status(gateway))))
        Error(router.MethodNotAllowed(methods)) ->
          Ok(api.allow(methods, "Photon status requires GET"))
        _ -> Error(api.Failure(404, "not_found", "Photon route not found"))
      }
    }),
  )
}

fn current_status(gateway: manager.Manager) -> wire.PhotonStatus {
  case config.pair() {
    Some(pair) ->
      wire.PhotonStatus(
        Some(pair.session),
        result.is_ok(manager.connected(gateway, pair)),
      )
    None -> wire.PhotonStatus(None, False)
  }
}
