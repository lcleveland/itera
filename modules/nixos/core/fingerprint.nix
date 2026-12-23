# itera's fingerprint-reader battery.
#
# Turns on fprintd so a fingerprint can authenticate you — but deliberately NOT at
# the initial login. The rule itera implements is: fingerprint works *after* you
# are logged in (the lock screen and in-session privilege prompts) but never *to*
# log in (neither a TTY `login` nor the graphical greeter).
#
# Why that split is even possible. DankMaterialShell drives both the greeter and
# the lock screen, but they authenticate through different paths:
#
#   - The initial login goes through the SYSTEM PAM stacks — `/etc/pam.d/greetd`
#     (greeter, which nixpkgs builds as a substack of `login`) and
#     `/etc/pam.d/login` (TTY). nixpkgs defaults
#     `security.pam.services.<svc>.fprintAuth` to `services.fprintd.enable`, so
#     enabling fprintd would otherwise add fingerprint to EVERY service, including
#     these. We explicitly set `fprintAuth = false` on the login-surface services
#     (`loginServices`) to keep it off the real login. The lock screen's *password*
#     path is a third, separate stack — `/etc/pam.d/dankshell`, declared by the
#     DankMaterialShell battery — which is also `fprintAuth = false`, for a
#     different reason: see the next bullet.
#   - The lock screen's *fingerprint* path does NOT use /etc/pam.d at all: DMS ships
#     its own self-contained pam_fprintd stack inside the package
#     (`<dms>/share/quickshell/dms/assets/pam/fprint`) and gates it purely on its
#     `enableFprint` setting plus a running fprintd. So enabling fprintd + DMS's
#     `enableFprint` gives fingerprint unlock on the lock screen while the login
#     stacks above stay password/key-only. That is why `dankshell` keeps
#     `fprintAuth = false`: a pam_fprintd inline there would be a SECOND
#     fingerprint prompt racing DMS's own context, not the one you want.
#
# Everything NOT in `loginServices` keeps fprintd's default (fingerprint allowed),
# so `sudo` and `polkit-1` get in-session fingerprint for privilege prompts for
# free — matching "usable once you have logged in".
#
# Why fprintd is kept resident. fprintd is a D-Bus-activated daemon that exits
# once it has gone unused for a while (~30s). That idle exit races the lock screen:
# DMS brings up its bundled `fprint` stack the instant the screen locks, and if
# fprintd is mid-shutdown at that moment pam_fprintd fails the whole attempt with
# `GetDevices failed: Remote peer disconnected`. DMS reads that as a PAM *error*
# rather than a rejected finger, and retries with an exponential backoff that tops
# out at 30s — so a single lost race leaves the lock screen effectively
# password-only for as long as you are standing in front of it. fprintd's own
# `--no-timeout` flag exists for exactly this: it keeps the daemon alive so there
# is no shutdown window to race. The reader itself is only claimed for the
# duration of a verify, so the cost is one idle process.
#
# Why fprintd is restarted on resume. The lock screen keeps a verify running, so
# closing the lid usually suspends mid-verify. libfprint then fails it with
# "Cannot run while suspended" and cannot close the device ("still busy with
# another operation"); after resume fprintd never answers again and the reader is
# dead until reboot. A restart after resume reopens the device cleanly.
#
# Enrollment is a one-time manual step per user (fprintd has no declarative print
# store): run `fprintd-enroll`. Enrolled prints live in /var/lib/fprint, which
# itera's impermanence layer persists (gated on this battery) so they survive the
# wiped root.
#
# Reader support: fprintd drives the reader through libfprint, so only readers
# libfprint has a driver for work. If `fprintd-enroll` says "No devices available"
# on a machine that has a reader, libfprint has no driver for that specific sensor
# (check its USB id against libfprint's supported-devices list). Notably the
# Validity/Synaptics VFS7552 family (USB 138a:0097 and related 138a:*/06cb:* chips)
# is NOT in libfprint — it needs the out-of-tree python-validity backend behind
# open-fprintd, which is not packaged in nixpkgs, so those readers are unsupported
# by this battery. See README (Ecosystem integration → fingerprint).
#
# Opt-out like the other core batteries: gated on the master `itera.enable` with
# `mkDefault` values, so it is on by default yet fully overridable.
{
  config,
  lib,
  ...
}:
let
  inherit (lib.options) mkOption;
  inherit (lib.modules) mkIf mkMerge mkDefault;
  inherit (lib.types)
    bool
    ints
    listOf
    str
    ;

  cfg = config.itera.fingerprint;
  dmsCfg = config.itera.desktop.dankMaterialShell;

  # Disable fprintAuth on each login-surface service. fprintd's per-service default
  # is `true` (once fprintd is enabled), so these explicit `false`s are what keep
  # fingerprint off the initial login. `login` implies `greetd`: on
  # 26.11 and later greetd's stack is a substack of `login` (so this toggle is
  # inert there), but before 26.11 it was built from default rules and would
  # otherwise carry pam_fprintd itself.
  loginPamServices = builtins.listToAttrs (
    map
      (name: {
        inherit name;
        value.fprintAuth = mkDefault false;
      })
      (
        cfg.loginServices
        ++ lib.optional (config.services.greetd.enable && builtins.elem "login" cfg.loginServices) "greetd"
      )
  );
in
{
  options.itera.fingerprint = {
    enable = mkOption {
      type = bool;
      default = true;
      description = ''
        Enable fingerprint-reader support (fprintd). Fingerprint authenticates the
        lock screen and in-session privilege prompts (sudo, polkit) but NOT the
        initial login (see {option}`itera.fingerprint.loginServices`). On by default
        whenever {option}`itera.enable` is set; set to `false` to opt out. Enroll a
        finger with {command}`fprintd-enroll`.
      '';
    };

    loginServices = mkOption {
      type = listOf str;
      default = [ "login" ];
      description = ''
        PAM services that are the *initial-login* surface, on which fingerprint auth
        is explicitly disabled (so a fingerprint can never log you in). The default
        `login` covers TTY/console login and the graphical greeter (`greetd` is
        disabled alongside it). Every other service
        keeps fprintd's default, so sudo/polkit still accept a fingerprint in-session.
      '';
    };

    maxTries = mkOption {
      type = ints.positive;
      default = 15;
      description = "Maximum fingerprint attempts on the DankMaterialShell lock screen.";
    };
  };

  config = mkIf (config.itera.enable && cfg.enable) (mkMerge [
    {
      services.fprintd.enable = mkDefault true;

      # Keep fingerprint off the initial-login PAM stacks (see header). The lock
      # screen's fingerprint path is DMS's own bundled stack, so this does not
      # affect lock-screen unlock.
      security.pam.services = loginPamServices;
    }

    # Keep fprintd resident instead of letting it idle out (see header).
    (mkIf config.services.fprintd.enable {
      systemd.services.fprintd.serviceConfig.ExecStart = [
        ""
        "${config.services.fprintd.package}/libexec/fprintd --no-timeout"
      ];

      # Reset the reader left wedged by a suspend mid-verify (see header).
      powerManagement.resumeCommands = "${config.systemd.package}/bin/systemctl try-restart fprintd.service";
    })

    # Tell the DMS lock screen to offer fingerprint unlock. DMS's settings are a
    # flat camelCase passthrough; `enableFprint`/`maxFprintTries` are real schema
    # keys. Gated on the desktop battery so we don't publish DMS settings when DMS
    # is off. Login-surface fingerprint stays off purely via
    # the `login`/`greetd` `fprintAuth = false` above.
    (mkIf dmsCfg.enable {
      itera.programs.dankMaterialShell.settings = {
        enableFprint = mkDefault true;
        maxFprintTries = mkDefault cfg.maxTries;
      };
    })
  ]);
}
