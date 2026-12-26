{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."packages/albedo_local_models" = mkGleamPackage {dir = ./.;};
  };
}
