{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/ask" = mkGleamPackage {dir = ./.;};
  };
}
