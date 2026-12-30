{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/albedo_proxy" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/runtime/services/albedo_acp_proxy.py ../../python/runtime/services/albedo_ws.py ../../python/runtime/services/albedo_proxy.py];
    };
  };
}
