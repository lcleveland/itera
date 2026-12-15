# Evaluation check for itera's desktop batteries (mango + DankMaterialShell).
#
# A full graphical VM boot is heavy and fragile in the NixOS test framework, so
# instead we evaluate a NixOS configuration with the desktop enabled and assert
# the generated config wires everything up: the mango compositor, the DMS shell,
# and the DMS greeter driving greetd with mango as both the greeter's compositor
# and the default session. `nix build` on this derivation forces the evaluation
# and fails loudly if any assertion is false.
{
  pkgs,
  lib,
  self,
  nixpkgs,
}:
let
  inherit
    (import ./lib.nix {
      inherit
        pkgs
        lib
        self
        nixpkgs
        ;
    })
    mkConfig
    mkCheckDrv
    hasPkgInfix
    userFile
    mangoLines
    ;

  # itera.enable alone brings up the desktop (opt-out): it defaults the shell
  # battery on, which pulls in mango and stands up the greeter. disko/impermanence
  # stay off (the mkConfig default) — this eval only exercises the desktop wiring.
  cfg = mkConfig [
    {
      # A hjem user so the home-layer battery (itera.programs.mango) is
      # evaluated — its `enable` follows itera.desktop.mango, so the mango
      # config.conf is generated without any extra opt-in here.
      users.users.alice = {
        isNormalUser = true;
        home = "/home/alice";
      };
      hjem.users.alice.enable = true;
    }
  ];

  # Same host with the editor's Nix language server opted out, to assert the
  # negative: no nixd on PATH and no Nix settings written into Zed's config.
  cfgNoNixLsp = mkConfig [
    { itera.desktop.editor.nixLanguageServer.enable = false; }
  ];

  # No compositor at all, to assert the session target is gated on the battery
  # rather than declared unconditionally.
  cfgNoDesktop = mkConfig [
    { itera.desktop.dankMaterialShell.enable = false; }
  ];

  # The look flipped to light, and the GTK battery switched off, to assert
  # Zed's color scheme follows it in both directions.
  cfgLightTheme = mkConfig [
    { itera.look.mode = "light"; }
  ];
  cfgNoTheme = mkConfig [
    { itera.desktop.theme.enable = false; }
  ];

  # Clipboard bridge opted out, and with select-to-copy opted in, to assert the
  # service gating in both directions. selectToCopy stays ON in the opted-out
  # fixture so the autocutsel half of the gate is actually exercised rather than
  # passing vacuously (it is off by default).
  cfgClipboardOff = mkConfig [
    {
      itera.desktop.clipboard.enable = false;
      itera.desktop.clipboard.selectToCopy = true;
    }
  ];
  cfgSelectToCopy = mkConfig [
    { itera.desktop.clipboard.selectToCopy = true; }
  ];

  greetdCommand = cfg.services.greetd.settings.default_session.command;

  mangoUserFiles = cfg.hjem.users.alice.xdg.config.files;
  mangoConf = mangoLines (userFile cfg "alice" "mango/config.conf");
  hasLine = key: value: lib.any (l: l.key == key && l.value == value) mangoConf;

  screencastSettings = cfg.xdg.portal.wlr.settings.screencast;

  # udiskie's tray icon SVG, reached through its unit's ExecStart and the config
  # file that points at with `-c`.
  udiskieExec = c: c.hjem.users.alice.systemd.services.udiskie.serviceConfig.ExecStart;
  udiskieIconOf =
    c:
    let
      udiskieConfig = builtins.readFile (lib.last (lib.splitString " -c " (udiskieExec c)));
    in
    builtins.readFile (
      lib.head (builtins.match ".*- (/nix/store/[^\n]*udiskie-tray-icon\\.svg).*" udiskieConfig)
    );

  # tuios with Claude Code on, and tuios opted out, for the integration checks.
  cfgTuiosClaude = mkConfig [
    {
      users.users.alice = {
        isNormalUser = true;
        home = "/home/alice";
      };
      hjem.users.alice.enable = true;
      itera.ai.claude.enable = true;
    }
  ];
  cfgNoTuios = mkConfig [
    {
      users.users.alice = {
        isNormalUser = true;
        home = "/home/alice";
      };
      hjem.users.alice.enable = true;
      itera.desktop.tuios.enable = false;
    }
  ];
  cfgTuiosClaudeNoTerm = mkConfig [
    {
      users.users.alice = {
        isNormalUser = true;
        home = "/home/alice";
      };
      hjem.users.alice.enable = true;
      itera = {
        ai.claude.enable = true;
        desktop.terminal.enable = false;
        desktop.dankMaterialShell.enable = false;
      };
    }
  ];
  cfgNoTuiosClaude = mkConfig [
    {
      itera = {
        ai.claude.enable = true;
        desktop.tuios.enable = false;
      };
    }
  ];
  weztermLua = c: userFile c "alice" "wezterm/wezterm.lua";
  tuiosToml = c: userFile c "alice" "tuios/config.d/nixos.toml";
  claudeSvc = c: c.hjem.users.alice.systemd.services.tuios-claude-integration;

  cfgTrayColor = mkConfig [
    {
      users.users.alice = {
        isNormalUser = true;
        home = "/home/alice";
      };
      hjem.users.alice.enable = true;
      itera.storage.trayIconColor = "#1a1c20";
    }
  ];

  # The update indicator's declarative settings — everything the widget knows is
  # baked in here at build time, so the checks below read the option rather than
  # the QML.
  updateIndicatorSettings = cfg.itera.programs.dankMaterialShell.plugins.iteraUpdate.settings;

  barConfigs = cfg.itera.programs.dankMaterialShell.settings.barConfigs;

  # A host adding its own widget: definitions of the bar lists merge with itera's.
  cfgExtraWidget = mkConfig [
    { itera.desktop.dankMaterialShell.bar.rightWidgets = lib.mkBefore [ "hostWidget" ]; }
  ];
  extraRight =
    (builtins.head cfgExtraWidget.itera.programs.dankMaterialShell.settings.barConfigs).rightWidgets;

  layoutChooser = cfg.itera.programs.dankMaterialShell.plugins.layoutChooser;

  # The rendered geoclue config. Read the text (not just the option) so the
  # `mkAfter` append is actually forced, and read it off a config with the shell
  # off too — nixpkgs only defines the entry when geoclue2 is on, so the append
  # must not conjure an orphan /etc/geoclue/geoclue.conf on a host without it.
  geoclueConf = cfg.environment.etc."geoclue/geoclue.conf".text;

  checks = {
    # DMS turns geoclue on for location, but nixpkgs' geoclue2 module emits no
    # `[ip]` section, so geoclue reads a null method and disables IP geolocation
    # ("Unknown IP source method '(null)'"). itera appends the section upstream
    # geoclue ships by default.
    "geoclue is enabled with the shell" = cfg.services.geoclue2.enable;
    "geoclue config declares an [ip] section" = lib.hasInfix "[ip]" geoclueConf;
    "geoclue IP source has a known method" = lib.hasInfix "method=ichnaea" geoclueConf;
    "geoclue config has no orphan entry without geoclue" =
      !(cfgNoDesktop.environment.etc ? "geoclue/geoclue.conf");

    # Shell battery pulls in the compositor.
    "mango compositor is enabled" = cfg.programs.mango.enable;
    "DankMaterialShell is enabled" = cfg.programs.dank-material-shell.enable;

    # mango registers a login session with the display manager.
    "mango registers a session package" = cfg.services.displayManager.sessionPackages != [ ];

    # DMS greeter drives greetd, rendered under mango.
    "DMS greeter is enabled" = cfg.programs.dms-greeter.enable;
    "greeter runs under mango" = cfg.programs.dms-greeter.compositor.name == "mango";
    "greetd is enabled" = cfg.services.greetd.enable;
    "greetd launches the dms-greeter" = lib.hasInfix "dms-greeter" greetdCommand;

    # Post-login session defaults to mango.
    "default session is mango" = cfg.services.displayManager.defaultSession == "mango";

    # Home layer: the mango user config is generated. Probing for the key forces
    # the hjem battery's gated config path (and its `configText`) to evaluate.
    "mango user config is generated" = mangoUserFiles ? "mango/config.conf";
    # No gesture overrides on this host, so mango's default gesture set renders.
    "default 3-finger focus gesture" = hasLine "gesturebind" "none,left,3,focusdir,left";
    "default 4-finger overview gesture" = hasLine "gesturebind" "none,up,4,enteroverview,";

    # Terminal battery ships WezTerm and wires SUPER+t to it. Its font comes
    # from the look (the fonts battery), not a font of its own.
    "terminal battery is enabled" = cfg.itera.desktop.terminal.enable;
    "SUPER+t spawns wezterm" = cfg.itera.desktop.mango.commands.terminal == "wezterm start";
    "wezterm package is installed" = hasPkgInfix "wezterm" cfg.environment.systemPackages;
    "terminal battery installs no font of its own" = !(hasPkgInfix "jetbrains-mono" cfg.fonts.packages);

    # tuios battery: WezTerm opens into it; its config.d file is per user, and
    # the Claude integration service only exists with Claude Code on.
    "tuios package is installed" = hasPkgInfix "tuios" cfg.environment.systemPackages;
    "socat is installed with tuios" = hasPkgInfix "socat" cfg.environment.systemPackages;
    "wezterm opens into tuios" = lib.hasInfix "/bin/tuios', 'attach' }" (weztermLua cfg);
    "wezterm kitty keyboard on for tuios" = lib.hasInfix "config.enable_kitty_keyboard = true" (
      weztermLua cfg
    );
    "tuios config.d is written" = lib.hasInfix "resume_agents = \"auto\"" (
      userFile cfg "alice" "tuios/config.d/nixos.toml"
    );
    "tuios approvals off without claude" =
      !(lib.hasInfix "approvals" (userFile cfg "alice" "tuios/config.d/nixos.toml"));
    "tuios claude service off without claude" =
      !(cfg.hjem.users.alice.systemd.services ? tuios-claude-integration);
    "tuios claude service with claude" =
      lib.hasInfix "integration install claude-code" cfgTuiosClaude.hjem.users.alice.systemd.services.tuios-claude-integration.serviceConfig.ExecStart;
    "tuios approvals with claude" = lib.hasInfix "approvals" (
      userFile cfgTuiosClaude "alice" "tuios/config.d/nixos.toml"
    );
    "tuios opt-out drops the package" = !(hasPkgInfix "tuios" cfgNoTuios.environment.systemPackages);
    "tuios opt-out leaves wezterm plain" = !(lib.hasInfix "tuios" (weztermLua cfgNoTuios));
    "tuios claude service has socat and sh on PATH" =
      lib.all (n: lib.any (p: lib.getName p == n) (claudeSvc cfgTuiosClaude).path)
        [
          "socat"
          "bash-interactive" # pkgs.bash
        ];
    "tuios wraps claude for agent teams" = cfgTuiosClaude.itera.ai.claude.package ? paths;
    # The wrapper is a symlinkJoin, the only claude package carrying `paths`.
    "claude unwrapped without tuios" = !(cfgNoTuiosClaude.itera.ai.claude.package ? paths);
    "tuios own popups off with DMS (the widget alerts)" =
      lib.hasInfix "notify = false" (tuiosToml cfg)
      && !(lib.hasInfix "notify = false" (tuiosToml cfgTuiosClaudeNoTerm));
    "tuios widget gets notify-send" =
      lib.hasSuffix "/bin/notify-send" cfg.itera.programs.dankMaterialShell.plugins.tuiosInbox.settings.notifySend;
    "tuios widget new-agent field follows claude" =
      cfgTuiosClaude.itera.programs.dankMaterialShell.plugins.tuiosInbox.settings.agent == "claude"
      && cfg.itera.programs.dankMaterialShell.plugins.tuiosInbox.settings.agent == "";
    "tuios leaves wezterm alone without the terminal battery" =
      !(cfgTuiosClaudeNoTerm.itera.programs.wezterm.settings ? default_prog);
    "tuios claude parts still on without terminal/DMS" = lib.hasInfix "approvals" (
      tuiosToml cfgTuiosClaudeNoTerm
    );
    "tuios inbox widget registered with DMS" =
      lib.hasSuffix "/bin/tuios" cfg.itera.programs.dankMaterialShell.plugins.tuiosInbox.settings.tuios;
    "default bar places tuiosInbox widget" = builtins.elem "tuiosInbox" (builtins.head barConfigs)
    .centerWidgets;
    "DMS popup body click runs the default action" =
      cfg.itera.programs.dankMaterialShell.settings.notificationPopupBodyInvokesAction;
    "tuios inbox widget off without DMS" =
      !(cfgTuiosClaudeNoTerm.itera.programs.dankMaterialShell.plugins ? tuiosInbox);
    "tuios inbox widget off without tuios" =
      !(cfgNoTuios.itera.programs.dankMaterialShell.plugins ? tuiosInbox);
    "tuios opt-out writes no config" =
      !(cfgNoTuios.hjem.users.alice.xdg.config.files ? "tuios/config.d/nixos.toml");

    # File-manager battery ships Nemo (default ON) and wires SUPER+f to it.
    "file-manager battery is enabled" = cfg.itera.desktop.fileManager.enable;
    "SUPER+f spawns nemo" = cfg.itera.desktop.mango.commands.fileBrowser == "nemo";

    # Calculator battery ships GNOME Calculator (default ON) and wires SUPER+c
    # (plus the XF86Calculator key) to it. dconf has to be on or the app forgets
    # its history and preferences on every launch.
    "calculator battery is enabled" = cfg.itera.desktop.calculator.enable;
    "SUPER+c spawns gnome-calculator" =
      cfg.itera.desktop.mango.commands.calculator == "gnome-calculator";
    "gnome-calculator package is installed" =
      hasPkgInfix "gnome-calculator" cfg.environment.systemPackages;
    "dconf is enabled for the calculator's settings" = cfg.programs.dconf.enable;

    # Editor battery ships Zed (default ON), claims the text handler, and wires
    # SUPER+e to it. It deliberately does NOT set EDITOR/VISUAL (GUI-default only).
    "editor battery is enabled" = cfg.itera.desktop.editor.enable;
    "SUPER+e spawns zeditor" = cfg.itera.desktop.mango.commands.editor == "zeditor";
    "zed-editor package is installed" = hasPkgInfix "zed-editor" cfg.environment.systemPackages;
    "zed is the default text/plain handler" =
      cfg.xdg.mime.defaultApplications."text/plain" == "dev.zed.Zed.desktop";

    # Video-player battery ships mpv (default ON) and claims the common video
    # types plus the stream schemes nothing else on the desktop claimed. No mango
    # bind on purpose: a player launched with no file is an empty window.
    "video-player battery is enabled" = cfg.itera.desktop.videoPlayer.enable;
    "mpv package is installed" = hasPkgInfix "mpv" cfg.environment.systemPackages;
    "mpv is the default video/mp4 handler" =
      cfg.xdg.mime.defaultApplications."video/mp4" == "mpv.desktop";
    "mpv is the default matroska handler" =
      cfg.xdg.mime.defaultApplications."video/x-matroska" == "mpv.desktop";
    "mpv claims the rtsp stream scheme" =
      cfg.xdg.mime.defaultApplications."x-scheme-handler/rtsp" == "mpv.desktop";
    # Hardware decoding is opt-in, so the default desktop writes NO system
    # mpv.conf at all and mpv behaves exactly as it does out of the box — which
    # is what mpv's own manual asks distributions to do. Forcing `hwdec` here
    # produced visibly corrupt video on a two-GPU host.
    "hardware decoding is off by default" = !cfg.itera.desktop.videoPlayer.hardwareDecoding;
    "no system mpv.conf by default" = !(cfg.environment.etc ? "mpv/mpv.conf");

    # Home layer: the WezTerm user config renders. Probing the key forces the hjem
    # battery's Lua `configText` (settings + font serialization) to evaluate.
    "wezterm user config is generated" = mangoUserFiles ? "wezterm/wezterm.lua";
    "wezterm config sets the look's mono font" =
      lib.hasInfix "wezterm.font('itera Mono')"
        mangoUserFiles."wezterm/wezterm.lua".text;
    "wezterm config sets the look's mono size" =
      lib.hasInfix "config.font_size = 12"
        mangoUserFiles."wezterm/wezterm.lua".text;

    # Home layer: the Zed user config renders. Probing the key forces the hjem
    # battery's gated config path (settings serialization) to evaluate.
    "zed user config is generated" = mangoUserFiles ? "zed/settings.json";

    # Session target: greetd execs mango directly, so itera has to bring up
    # `graphical-session.target` itself — xdg-desktop-portal 1.22+ has
    # `Requisite=` on it and cannot start otherwise (no file picker, no
    # screencast, no color-scheme). The binding is what pulls the real target up.
    "mango-session target is declared" = cfg.systemd.user.targets ? "mango-session";
    "mango-session binds to graphical-session.target" =
      cfg.systemd.user.targets.mango-session.bindsTo == [ "graphical-session.target" ];
    "mango-session target is absent without the compositor" =
      !(cfgNoDesktop.systemd.user.targets ? "mango-session");

    # Zed follows the system look rather than Zed's own `mode = "system"`,
    # which asks the portal and falls back to LIGHT when nothing answers.
    "zed pins the dark color scheme by default" = cfg.itera.programs.zed.settings.theme.mode == "dark";
    "zed follows look.mode = light" = cfgLightTheme.itera.programs.zed.settings.theme.mode == "light";
    # DMS renders the themes (tests/look-apps-eval.nix covers DMS off).
    "zed's themes are DMS's DankShell pair" =
      cfg.itera.programs.zed.settings.theme.dark == "DankShell Dark"
      && cfg.itera.programs.zed.settings.theme.light == "DankShell Light";
    "zed sets no theme when the theme battery is off" =
      !(cfgNoTheme.itera.programs.zed.settings ? theme);

    # Nix language server (default ON): nixd + nixfmt land on PATH and Zed's
    # settings select nixd (disabling nil) with nixfmt format-on-save.
    "nixd is installed" = hasPkgInfix "nixd" cfg.environment.systemPackages;
    "nixfmt is installed" = hasPkgInfix "nixfmt" cfg.environment.systemPackages;
    "zed selects nixd for Nix" =
      cfg.itera.programs.zed.settings.languages.Nix.language_servers == [
        "nixd"
        "!nil"
      ];
    "zed formats Nix on save with nixfmt" =
      cfg.itera.programs.zed.settings.languages.Nix.format_on_save == "on"
      && cfg.itera.programs.zed.settings.languages.Nix.formatter.external.command == "nixfmt";

    # Opting the Nix LSP out drops the binary and writes no Nix settings.
    "nixd absent when disabled" = !hasPkgInfix "nixd" cfgNoNixLsp.environment.systemPackages;
    "no Nix settings when disabled" = !(cfgNoNixLsp.itera.programs.zed.settings ? languages);

    # Clipboard bridge battery (default ON with the desktop): ships wl-clipboard and
    # the two always-on bridge user services. Both are load-bearing — mango does not
    # sync the X11 and Wayland selections natively, so neither direction works
    # without them. Gated off with the desktop or its toggle.
    "clipboard bridge battery is enabled" = cfg.itera.desktop.clipboard.enable;
    "wl-clipboard is installed by default" = hasPkgInfix "wl-clipboard" cfg.environment.systemPackages;
    "clipboard wayland-to-x11 bridge service present" =
      cfg.systemd.user.services ? "itera-clipboard-wayland-to-x11";
    # The reverse direction (copy OUT of XWayland apps) must be present too — it
    # has no native XWayland fallback on mango.
    "clipboard x11-to-wayland bridge service present" =
      cfg.systemd.user.services ? "itera-clipboard-x11-to-wayland";

    # Bound to the graphical session rather than default.target. PartOf= is what
    # lets a session (or XWayland) restart cycle the daemons instead of leaving the
    # X11→Wayland loop spinning against a dead DISPLAY while looking healthy.
    "clipboard bridges are bound to the graphical session" =
      let
        unit = cfg.systemd.user.services."itera-clipboard-x11-to-wayland";
      in
      unit.partOf == [ "graphical-session.target" ]
      && unit.wantedBy == [ "graphical-session.target" ]
      && unit.after == [ "graphical-session.target" ];
    # The X11→Wayland loop exits when its display dies, so restarts must not trip
    # systemd's start rate limit.
    "clipboard bridges disable the start rate limit" =
      cfg.systemd.user.services."itera-clipboard-x11-to-wayland".startLimitIntervalSec == 0;

    # autocutsel links ONE selection to the X11 cut buffer, so select-to-copy must
    # start BOTH halves — a lone instance has nothing to link against and does
    # nothing at all (which is what the old always-on PRIMARY unit did).
    "select-to-copy is off by default" =
      !(cfg.systemd.user.services ? "itera-clipboard-autocutsel-primary")
      && !(cfg.systemd.user.services ? "itera-clipboard-autocutsel-clipboard");
    "select-to-copy starts both autocutsel halves" =
      (cfgSelectToCopy.systemd.user.services ? "itera-clipboard-autocutsel-primary")
      && (cfgSelectToCopy.systemd.user.services ? "itera-clipboard-autocutsel-clipboard");

    # Gated off: no bridge services when the battery is disabled.
    "clipboard bridge gated off when disabled" =
      !(cfgClipboardOff.systemd.user.services ? "itera-clipboard-wayland-to-x11")
      && !(cfgClipboardOff.systemd.user.services ? "itera-clipboard-x11-to-wayland")
      && !(cfgClipboardOff.systemd.user.services ? "itera-clipboard-autocutsel-primary");

    # Electron/Chromium apps must run on native Wayland, or they never reach the
    # ScreenCast portal and screen sharing silently produces an empty stream.
    "Electron apps run on native Wayland" = cfg.environment.sessionVariables.NIXOS_OZONE_WL == "1";

    # Screencast battery pins the portal's source picker. Left unset, xdg-desktop-
    # portal-wlr walks a cascade of dmenu programs itera does not ship and every
    # share request dies with "no output found".
    "screencast battery is enabled" = cfg.itera.desktop.screencast.enable;
    "screencast picker is configured" =
      screencastSettings.chooser_type == "dmenu" && screencastSettings.chooser_cmd != "";
    # dmenu mode is what makes `Window:` sources selectable, not just whole outputs.
    "screencast picker is the DMS chooser" =
      lib.hasInfix "itera-screencast-chooser" screencastSettings.chooser_cmd;
    "screencast chooser plugin is registered" =
      cfg.itera.programs.dankMaterialShell.plugins ? screencastChooser;
    # On PATH so the picker can be replayed by hand instead of only through a live
    # call — it reaches the portal by absolute path either way.
    "screencast chooser is on PATH" =
      hasPkgInfix "itera-screencast-chooser" cfg.environment.systemPackages;
    # Uncapped by default: the option exists, but no max_fps key is emitted unless
    # someone asks for one.
    "screencast frame rate is uncapped by default" = !(screencastSettings ? max_fps);

    # Gated off: nothing written to the portal config without a compositor.
    "screencast battery is inert without a compositor" =
      !(cfgNoDesktop.xdg.portal.wlr.settings ? screencast);

    # udiskie's tray icon is a Material Symbols glyph (the font DMS draws its own
    # bar icons with) in the look's text colour, not the Adwaita drive icon.
    "udiskie tray icon is itera's Material Symbols glyph" = lib.hasInfix "fill=\"#e2e9ed\"" (
      udiskieIconOf cfg
    );
    "udiskie tray icon color is configurable" = lib.hasInfix "fill=\"#1a1c20\"" (
      udiskieIconOf cfgTrayColor
    );
    "udiskie runs as a session-bound user unit" =
      let
        u = cfg.hjem.users.alice.systemd.services.udiskie;
      in
      u.wantedBy == [ "mango-session.target" ]
      && u.partOf == [ "mango-session.target" ]
      &&
        u.after == [
          "mango-session.target"
          "dms.service"
        ]
      && lib.hasInfix " --appindicator " (udiskieExec cfg);
    "mango config.conf has no udiskie line" = !(lib.any (l: lib.hasInfix "udiskie" l.value) mangoConf);

    # Layout chooser: DMS's built-in `layout` widget (current layout, click for a
    # chooser) on the bar, plus a `#layout` launcher plugin and a key to open it.
    "default bar places DMS layout widget" = builtins.elem "layout" (builtins.head barConfigs)
    .leftWidgets;
    # DMS keys plugin settings by plugin.json's id, itera by the attribute name.
    "layout chooser plugin id matches its attribute" =
      (builtins.fromJSON (builtins.readFile "${layoutChooser.src}/plugin.json")).id == "layoutChooser";
    "layout chooser lists every mango layout" =
      layoutChooser.settings.layouts == self.lib.mango.supportedLayouts;
    "layout chooser dispatches through mmsg" = lib.hasSuffix "/bin/mmsg" layoutChooser.settings.mmsg;
    "layout chooser keybind opens the launcher" =
      hasLine "binds" "SUPER+CTRL,n,spawn_shell,dms ipc call spotlight openQuery '#layout '";
    "layout chooser is inert without the shell" =
      !(cfgNoDesktop.itera.programs.dankMaterialShell.plugins ? layoutChooser);

    # Update indicator: a read-only dank-bar widget reporting when the itera
    # repository has moved on from the revision this system was built with.
    "update indicator battery is enabled" = cfg.itera.desktop.updateIndicator.enable;
    "update indicator plugin is registered" =
      cfg.itera.programs.dankMaterialShell.plugins ? iteraUpdate;
    # The widget is inert without the helper: no command, no check, no signal.
    "update indicator check command is wired" =
      lib.hasInfix "itera-update-check" updateIndicatorSettings.checkCommand;
    # Same reasoning as the screencast chooser: a status indicator you cannot
    # interrogate by hand is miserable to debug.
    "update indicator check tool is on PATH" =
      hasPkgInfix "itera-update-check" cfg.environment.systemPackages;
    # Registering only installs the plugin — a dank-bar widget renders solely
    # when its id appears in a bar config's widget list.
    "host bar widget is added, not replacing itera's" =
      builtins.head extraRight == "hostWidget" && builtins.elem "iteraUpdate" extraRight;
    "default bar places iteraUpdate widget" = builtins.elem "iteraUpdate" (builtins.head barConfigs)
    .rightWidgets;
    # `lockedRev` is the whole local half of the comparison. It must always be a
    # string: empty when itera came from a dirty checkout (as it does in this
    # eval), a commit sha otherwise — never null, which the QML cannot render.
    "update indicator locked revision is a string" =
      builtins.isString updateIndicatorSettings.lockedRev;
    # Nothing polls github.com on a host with no desktop to render the pill.
    "update indicator is inert without the shell" =
      !(cfgNoDesktop.itera.programs.dankMaterialShell.plugins ? iteraUpdate);
  };

in
mkCheckDrv "itera-desktop-eval" checks
