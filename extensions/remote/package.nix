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
        ../../python/runtime/services/albedo_visits.py
        ../../python/runtime/services/mesh/__init__.py
        ../../python/runtime/services/mesh/api.py
        ../../python/runtime/services/mesh/boards.py
        ../../python/runtime/services/mesh/browsers.py
        ../../python/runtime/services/mesh/git/__init__.py
        ../../python/runtime/services/mesh/git/checkpoint.py
        ../../python/runtime/services/mesh/git/copies.py
        ../../python/runtime/services/mesh/controller.py
        ../../python/runtime/services/mesh/directory.py
        ../../python/runtime/services/mesh/membership.py
        ../../python/runtime/services/mesh/quorum.py
        ../../python/runtime/services/mesh/reattach.py
        ../../python/runtime/services/mesh/recovery/__init__.py
        ../../python/runtime/services/mesh/recovery/archive.py
        ../../python/runtime/services/mesh/recovery/identity.py
        ../../python/runtime/services/mesh/recovery/ownership.py
        ../../python/runtime/services/mesh/recovery/snapshot.py
        ../../python/runtime/services/mesh/replica/__init__.py
        ../../python/runtime/services/mesh/replica/cache.py
        ../../python/runtime/services/mesh/replica/pull.py
        ../../python/runtime/services/mesh/replica/service.py
        ../../python/runtime/services/mesh/serve.py
        ../../python/runtime/services/mesh/wire.py
        ../../python/runtime/wire/albedo_file_values.py
        ../../python/runtime/wire/albedo_passages.py
      ];
    };
  };
}
