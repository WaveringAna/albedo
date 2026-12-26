{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/rex" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/execution/albedo_plugins/rex.py];
    };
  };
}
