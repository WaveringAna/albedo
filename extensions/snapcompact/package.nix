{
  perSystem = {mkGleamPackage, ...}: {
    gleamProjects."extensions/snapcompact" = mkGleamPackage {
      dir = ./.;
      runtime.files = [../../python/bindings/session/albedo_plugins/transcript.py ../../python/runtime/wire/albedo_passages.py];
    };
  };
}
