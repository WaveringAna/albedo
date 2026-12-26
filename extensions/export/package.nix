{
  perSystem = {
    config,
    mkGleamPackage,
    ...
  }: {
    gleamProjects."extensions/export" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/runtime/services/albedo_redaction ../../python/runtime/services/albedo_redact.py];
      runtime.bin = [config.packages.model];
    };
  };
}
