{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/nexus" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/runtime/services/albedo_nexus_login.py];
    };
  };
}
