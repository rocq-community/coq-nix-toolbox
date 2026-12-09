# This file is a toolbox file to parse a .nix directory and make
# 1. a nix overlay
# 2. a shell and a build derivation
with builtins;
let
  toolboxDir = ./.;
  get-path = src: f: let local = src + "/.nix/${f}"; in
    if pathExists local then local else ./. + "/.nix/${f}";
in
{
  src ? ./., # provide the current directory
  config-file ? get-path src "config.nix",
  fallback-file ? get-path src "fallback-config.nix",
  nixpkgs-file ? get-path src "nixpkgs.nix",
  shellHook-file ? get-path src "shellHook.sh",
  overlays-dir ? get-path src "overlays",
  rocq-overlays-dir ? get-path src "rocq-overlays",
  coq-overlays-dir ? get-path src "coq-overlays",
  ocaml-overlays-dir ? get-path src "ocaml-overlays",
  ci-matrix ? false,
  config ? {},
  override ? {},
  coq-override ? {},
  ocaml-override ? {},
  global-override ? {},
  withEmacs ? false,
  print-env ? false,
  do-nothing ? false,
  update-nixpkgs ? false,
  job ? null,
  bundle ? null,
  inNixShell ? null,
  system ? builtins.currentSystem,
}@args:
let
  optionalImport = f: d:
    if (isPath f || isString f) && pathExists f then import f else d;
  optionalImportWithArgs =
    file: args: d:
    let
      f = optionalImport file d;
      fargs = builtins.functionArgs f;
    in
    if builtins.isFunction f then f (builtins.intersectAttrs fargs args) else f;
  do-nothing = (args.do-nothing or false) || update-nixpkgs || ci-matrix;
  unNull = default: value: if isNull value then default else value;
  fallback-config = optionalImportWithArgs fallback-file {
    inherit (initial.pkgs) lib;
  } { };
  initial = {
    config = (optionalImport config-file fallback-config)
              // config;
    nixpkgs = optionalImport nixpkgs-file (throw "cannot find nixpkgs");
    pkgs = import initial.nixpkgs {
      inherit system;
    };
    src = src;
    lib = (initial.pkgs.rocqPackages.lib or tmp-pkgs.lib)
          // { diag = f: x: f x x; };
    inherit overlays-dir rocq-overlays-dir coq-overlays-dir ocaml-overlays-dir;
    inherit global-override override coq-override ocaml-override;
    inherit system;
  };
  my-throw = x: throw "Coq nix toolbox error: ${x}";
  tryToJson =
    let
      serializable = node:
        if isFunction node then
          false
        else if isAttrs node then
          all serializable (attrValues node)
        else if isList node then
          all serializable node
        else
          true;
    in x: name:
      if serializable x then
        toJSON x
      else
        toJSON {
          error = "Cannot serialize ${name} to JSON";
        };
in
with initial.lib; let
  inNixShell = args.inNixShell or trivial.inNixShell;
  setup = switch initial.config.format [
    { case = "1.0.0";        out = import ./config-parser-1.0.0 initial; }
    { case = x: !isString x; out = my-throw "config.format must be a string."; }
  ] (my-throw "config.format ${initial.config.format} not supported");
  instances = setup.instances;
  selectedBundle = let dflt = setup.config.default-bundle; in
    if isNull bundle || bundle == "_all" then dflt else bundle;
  allBundles = bundle == "_all";
  selected-instance = instances."${selectedBundle}";
  shellHook = readFile shellHook-file
      + optionalString print-env "\nprintNixEnv; exit"
      + optionalString update-nixpkgs "\nupdateNixpkgsUnstable; exit"
      + optionalString ci-matrix "\nnixBundles; exit";
  jsonBundles = toJSON (attrNames setup.bundles);
  jsonBundleSet = tryToJson setup.bundles "jsonBundleSet";
  jsonBundle = tryToJson selected-instance.bundle "jsonBundle";
  coq-lsp = if selected-instance.pkgs.rocqPackages?coq-lsp then
     [ selected-instance.pkgs.rocqPackages.coq-lsp ] else [];
  vscoq = if selected-instance.pkgs.rocqPackages?vscoq-language-server
          then [ selected-instance.pkgs.rocqPackages.vscoq-language-server ]
          else
            if selected-instance.pkgs.rocqPackages?vsrocq-language-server
            then [ selected-instance.pkgs.rocqPackages.vsrocq-language-server ]
            else [];
  emacs = selected-instance.pkgs.emacs.pkgs.withPackages
    (epkgs: with epkgs.melpaPackages; [ proof-general ]);
  emacsInit = ./emacs-init.el;

  jsonSetupConfig = tryToJson setup.config "jsonSetupConfig";

  ciByBundle = flip mapAttrs setup.instances (_: v:
    mapAttrs (_: x: map (x: x.name) x) v.ci.set);
  jsonCIbyBundle = toJSON ciByBundle;

  ciByJob =
    let
      jobs-list = attrValues (flip mapAttrs ciByBundle (tn: tv:
        flip mapAttrs tv (jn: jv: {${tn} = jv;})));
      push-list = foldAttrs (n: a: [n] ++ a) [];
    in
      flip mapAttrs (push-list jobs-list)
        (jn: jv: mapAttrs (_: flatten) (push-list jv));
  jsonCIbyJob = toJSON ciByJob;

  mkDeriv = shell:
  if !inNixShell then shell
  else with selected-instance; shell.overrideAttrs (old: {
    inherit (setup.config) nixpkgs coqproject;
    inherit jsonBundle jsonBundles jsonSetupConfig jsonCIbyBundle jsonBundleSet
            jsonCIbyJob shellHook toolboxDir selectedBundle
            jsonPkgsDeps jsonPkgsRevDeps jsonActionFile;

    bundles = attrNames setup.bundles;

    passthru = (old.passthru or {}) // {inherit action pkgs;};

    coq_version = optionalString (!do-nothing)
       pkgs.rocqPackages.rocq-core.rocq-version;

    nativeBuildInputs = optionals (!do-nothing)
      ((old.nativeBuildInputs or []) ++ coq-lsp ++ vscoq) ++ [ pkgs.remarshal ];

    propagatedNativeBuildInputs = optionals (!do-nothing)
      (old.propagatedNativeBuildInputs or []);

    buildInputs = optionals (!do-nothing) (old.buildInputs or []);

    propagatedBuildInputs = optionals (!do-nothing)
      (old.propagatedBuildInputs or []);
  }
  // optionalAttrs withEmacs {
      inherit emacsInit;
      emacsBin = "${emacs}" + "/bin/emacs";
  });

  nix-ci = job: map mkDeriv (if allBundles
    then flatten (mapAttrsToList (_: i: i.ci.subpkgs job) instances)
    else instances.${selectedBundle}.ci.subpkgs job);
  nix-default = if allBundles
    then mapAttrsToList (_: i: mkDeriv i.this-shell-pkg) instances
    else mkDeriv selected-instance.this-shell-pkg;
  nix-auto = if isNull job then nix-default else nix-ci job;
  in
if !isDerivation nix-auto then nix-auto
else nix-auto.overrideAttrs (o: {
  passthru = (o.passthru or {})
             // { inherit initial setup shellHook;
                  inherit nix-default nix-ci nix-auto; };
})
