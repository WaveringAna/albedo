{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/remote" = mkGleamPackage {
      dir = ./.;
      runtime.files = [
        ../../python/bindings/execution/albedo_plugins/remote.py
        ../../python/bindings/execution/albedo_plugins/remote_commands.py
        ../../python/bindings/execution/albedo_plugins/remote_errors.py
        ../../python/albedo_plugins/remote_iroh.py
        ../../python/bindings/execution/albedo_plugins/remote_ref.py
        ../../python/runtime/wire/albedo_file_values.py
        ../../python/runtime/wire/albedo_passages.py
      ];
    };
  };
}
