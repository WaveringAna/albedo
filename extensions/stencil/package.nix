{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/stencil" = mkGleamPackage {dir = ./.;};
  };
}
