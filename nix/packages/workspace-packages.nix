# Discover libraries and extension packages without changing their dependency layers.
{lib}: let
  repo = ../..;
  roots = [(repo + "/packages") (repo + "/extensions")];
  directories = lib.concatMap (root:
    map (name: root + "/${name}") (lib.attrNames (lib.filterAttrs
      (name: type: type == "directory" && builtins.pathExists (root + "/${name}/gleam.toml"))
      (builtins.readDir root))))
  roots;
  projects = lib.listToAttrs (map (path:
    lib.nameValuePair
    (builtins.fromTOML (builtins.readFile (path + "/gleam.toml"))).name
    path)
  directories);
  names = lib.attrNames projects;
  dir = name: projects.${name};
  compiled = path: [
    (path + "/gleam.toml")
    (lib.fileset.maybeMissing (path + "/src"))
    (lib.fileset.maybeMissing (path + "/priv"))
  ];
in {
  inherit repo names dir compiled;
  sources = lib.fileset.unions (lib.concatMap (name: compiled (dir name)) names);
}
