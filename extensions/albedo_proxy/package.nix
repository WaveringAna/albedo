{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/albedo_proxy" = mkGleamPackage {dir = ./.;};
  };
}
