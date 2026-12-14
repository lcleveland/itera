# itera's package overlay. Exposes itera's own packages (pkgs/default.nix)
# under `pkgs.itera.*` and is the place for any package overrides the curated
# experience needs.
_inputs: final: prev:
let
  # Defaults for every FHS app (OnlyOffice, Steam, AppImages…). `args` may be a
  # fixed-point function (`finalAttrs: { … }`, e.g. caido-desktop).
  # • buildFHSEnv defaults to bwrap `--die-with-parent`, so an FHS app dies with
  #   whatever spawned it. Nemo launches opened files as its own children, so
  #   closing Nemo closed the document. Flip the default only; a package that sets
  #   `dieWithParent` itself keeps its value.
  # • The sandbox's /etc hides the host's /etc/xdg, so xdg-open never sees the
  #   system mimeapps.list and opens links in whatever browser it finds first
  #   (e.g. google-chrome instead of the default). Bind it in; the package's own
  #   extraBwrapArgs still apply after it.
  fhsDefaults =
    a:
    {
      dieWithParent = false;
    }
    // a
    // {
      extraBwrapArgs = [ "--ro-bind-try /etc/xdg /etc/xdg" ] ++ (a.extraBwrapArgs or [ ]);
    };
  withFHSDefaults =
    build: args:
    build (
      if prev.lib.isFunction args then finalAttrs: fhsDefaults (args finalAttrs) else fhsDefaults args
    );
in
{
  itera = import ../pkgs { pkgs = final; };

  buildFHSEnv = withFHSDefaults prev.buildFHSEnv;
  buildFHSEnvBubblewrap = withFHSDefaults prev.buildFHSEnvBubblewrap;
}
