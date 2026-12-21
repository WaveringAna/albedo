{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/nexus" = mkGleamPackage {dir = ./.;};
  };
}
