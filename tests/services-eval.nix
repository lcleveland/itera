# Evaluation check for itera's opt-in service/system batteries:
# printing, gaming, local-AI (ollama/open-webui), and the keyboard-layout battery.
#
# Each battery is exercised in its own `mkConfig` so the enable-gating and the
# generated NixOS config can be asserted independently. `nix build` forces
# evaluation and fails loudly if any assertion is false.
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
    hasPkgName
    ;

  # ── printing ─────────────────────────────────────────────────────────────
  printing = mkConfig [ { itera.printing.enable = true; } ];

  # ── gaming ───────────────────────────────────────────────────────────────
  gaming = mkConfig [ { itera.gaming.enable = true; } ];

  # A gaming host that would rather keep `joydev` disabled, to assert the
  # carve-out below is a `mkDefault` a host can still force back off.
  gamingJoydevForced = mkConfig [
    {
      itera.gaming.enable = true;
      nix-mineral.kernel-modules.disable.joydev = lib.mkForce true;
    }
  ];

  # nix-mineral renders its disable list as modprobe `install <module> <helper>`
  # lines; a module is disabled iff it has such a line.
  kmoduleDisabled =
    c: module:
    lib.any (line: lib.hasPrefix "install ${module} " line) (
      lib.splitString "\n" c.environment.etc."modprobe.d/nix-mineral_disable-kmodules.conf".text
    );

  # ── local AI: CPU path (nvidia off) ───────────────────────────────────────
  aiCpu = mkConfig [
    {
      itera.ai.ollama.enable = true;
      itera.ai.openWebui.enable = true;
    }
  ];

  # ── local AI: explicit CUDA without the nvidia battery → warning ──────────
  aiCudaNoGpu = mkConfig [
    {
      itera.ai.ollama.enable = true;
      itera.ai.ollama.acceleration = "cuda";
    }
  ];

  # ── AI: vLLM (needs the nvidia battery + container toolkit) ─────────────
  vllm = mkConfig [
    {
      itera.nvidia.enable = true;
      itera.ai.vllm = {
        enable = true;
        models = [ "Qwen/Qwen3-8B" ];
      };
    }
  ];
  vllmNoGpu = mkConfig [ { itera.ai.vllm.enable = true; } ];
  failedAssertions = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);

  # ── AI: Claude Code CLI (opt-in, independent of ollama) ───────────────────
  claude = mkConfig [ { itera.ai.claude.enable = true; } ];

  # ── AI: Claude ACP adapter (opt-in, independent of the CLI) ───────────────
  claudeAcp = mkConfig [ { itera.ai.claude.acp.enable = true; } ];

  # ── keyboard ──────────────────────────────────────────────────────────────
  keyboard = mkConfig [ { itera.keyboard.variant = "colemak_dh"; } ];

  # ── firmware (opt-out) ─────────────────────────────────────────────────────
  firmwareOff = mkConfig [ { itera.firmware.enable = false; } ];

  checks = {
    # ── printing ─────────────────────────────────────────────────────────
    "printing off by default" = !(mkConfig [ ]).services.printing.enable;
    "printing enables CUPS" = printing.services.printing.enable;
    "printing ships the default HP driver" = hasPkgName "hplip" printing.services.printing.drivers;
    "printing enables avahi discovery" = printing.services.avahi.enable;
    "printing opens the discovery firewall" = printing.services.avahi.openFirewall;
    "printing installs the GUI by default" = printing.services.system-config-printer.enable;

    # ── gaming ─────────────────────────────────────────────────────────────
    "gaming off by default" = !(mkConfig [ ]).programs.steam.enable;
    "gaming enables Steam" = gaming.programs.steam.enable;
    "gaming ships Proton-GE" = hasPkgName "proton-ge-bin" gaming.programs.steam.extraCompatPackages;
    "gaming enables gamescope" = gaming.programs.gamescope.enable;
    "gaming enables gamemode" = gaming.programs.gamemode.enable;
    # nix-mineral's `joystick-drivers` combo sweeps up `joydev`, killing the
    # legacy /dev/input/js* API that SDL1-era titles still read. Gaming carves
    # out exactly that one module — the rest of the combo (gameport/serial
    # adapters) stays disabled, and a host can force it back off.
    "joydev disabled without gaming" = kmoduleDisabled (mkConfig [ ]) "joydev";
    "gaming re-enables joydev" = !(kmoduleDisabled gaming "joydev");
    "gaming leaves the rest of the joystick combo disabled" =
      kmoduleDisabled gaming "analog" && kmoduleDisabled gaming "sidewinder";
    "joydev carve-out is overridable" = kmoduleDisabled gamingJoydevForced "joydev";

    # ── local AI ───────────────────────────────────────────────────────────
    "ai off by default" = !(mkConfig [ ]).services.ollama.enable;
    "ai enables ollama" = aiCpu.services.ollama.enable;
    "ai enables open-webui" = aiCpu.services.open-webui.enable;
    # `ollama` and `ollama-cuda` share the pname "ollama", so distinguish the
    # selected build by its derivation, not its name. nvidia off + auto must pick
    # a DIFFERENT build than an explicit cuda selection — proving the branch.
    "ai auto picks a non-CUDA build without a GPU" =
      aiCpu.services.ollama.package.drvPath != aiCudaNoGpu.services.ollama.package.drvPath;
    "ai auto build matches the plain ollama package" =
      lib.getName aiCpu.services.ollama.package == "ollama";
    # Explicit CUDA without the nvidia battery warns about the CPU fallback.
    "ai warns on CUDA without nvidia" = lib.any (
      w: lib.hasInfix "fall back to CPU" w
    ) aiCudaNoGpu.warnings;
    # vLLM: an on-demand template unit (never at boot), its helper on PATH, the
    # polkit toggle, and a hard requirement on the GPU.
    "vllm off by default" = !((mkConfig [ ]).systemd.services ? "vllm@");
    "vllm adds the template unit" = vllm.systemd.services ? "vllm@";
    "vllm unit is not wanted at boot" = vllm.systemd.services."vllm@".wantedBy == [ ];
    "vllm enables podman" = vllm.virtualisation.podman.enable;
    "vllm helper on PATH" = hasPkgName "itera-vllm" vllm.environment.systemPackages;
    "vllm adds the download unit" = vllm.systemd.services ? "vllm-download@";
    "vllm polkit rule covers serve, download and delete" =
      lib.hasInfix "vllm(-download|-delete)?@" vllm.security.polkit.extraConfig;
    "vllm adds the delete unit" = vllm.systemd.services ? "vllm-delete@";
    "vllm asserts a GPU" = lib.any (lib.hasInfix "itera.ai.vllm needs") (failedAssertions vllmNoGpu);
    "vllm with GPU passes its assertion" =
      !(lib.any (lib.hasInfix "itera.ai.vllm") (failedAssertions vllm));
    # Claude Code CLI is opt-in: absent by default, on the system PATH once enabled.
    "claude cli off by default" = !(hasPkgName "claude-code" (mkConfig [ ]).environment.systemPackages);
    "claude cli installed when opted in" = hasPkgName "claude-code" claude.environment.systemPackages;
    # Claude ACP adapter: off by default, follows the CLI toggle, and can be
    # enabled on its own.
    "claude acp adapter off by default" =
      !(hasPkgName "claude-agent-acp" (mkConfig [ ]).environment.systemPackages);
    "claude acp adapter follows the CLI toggle" =
      hasPkgName "claude-agent-acp" claude.environment.systemPackages;
    "claude acp adapter installable on its own" =
      hasPkgName "claude-agent-acp" claudeAcp.environment.systemPackages;

    # ── firmware ───────────────────────────────────────────────────────────
    # Opt-out battery: fwupd is on by default and turns off cleanly.
    "fwupd on by default" = (mkConfig [ ]).services.fwupd.enable;
    "fwupd disabled when battery off" = !firmwareOff.services.fwupd.enable;

    # ── keyboard ───────────────────────────────────────────────────────────
    "keyboard defaults to us" = (mkConfig [ ]).services.xserver.xkb.layout == "us";
    "keyboard variant applied to xkb" = keyboard.services.xserver.xkb.variant == "colemak_dh";
    "keyboard drives the console layout" = keyboard.console.useXkbConfig;
  };
in
mkCheckDrv "itera-services-eval" checks
