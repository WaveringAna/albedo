{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/colab" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/albedo_plugins/colab.py ../../python/albedo_plugins/colab_models.py ../../python/runtime/services/albedo_ws.py ../../python/runtime/services/albedo_proxy.py ../../python/runtime/services/albedo_proxy_http.py];
    };
  };
}
