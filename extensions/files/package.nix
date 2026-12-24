{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/files" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/execution/albedo_plugins/files.py ../../python/runtime/wire/albedo_file_values.py ../../python/runtime/wire/albedo_passages.py];
    };
  };
}
