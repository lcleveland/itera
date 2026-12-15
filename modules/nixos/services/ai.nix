# itera's AI battery.
#
# Runs local LLM inference (ollama) and, optionally, the open-webui chat UI in
# front of it, plus the Claude Code CLI. All of it is opt-IN (off by default):
# the local-inference paths pull in large model-runtime packages wanted only on a
# workstation with the hardware for it, and the CLI is a per-preference tool.
#
# GPU acceleration: `ollama.acceleration` selects the ollama build/package. `auto`
# picks the CUDA build when the nvidia battery is on and the plain (CPU) build
# otherwise. This composes with `itera.nvidia.containerToolkit` for containerised
# GPU workloads. A warning fires if the CUDA build is requested without the nvidia
# battery, since it then just falls back to CPU at runtime with no GPU offload.
#
# Claude Code (`claude.enable`) installs Anthropic's agentic CLI system-wide.
# Under itera's default-on impermanence its per-user state (`~/.claude`,
# `~/.claude.json`) is already persisted, so the login survives the wiped root.
#
# Claude ACP (`claude.acp.enable`) installs the `claude-agent-acp` adapter, which
# plugs Claude Code into an Agent Client Protocol client — namely Zed's agent
# panel. It defaults to following `claude.enable` (enabling the CLI brings the
# adapter too), and can be toggled independently. When the editor battery
# (`itera.desktop.editor`) is on it is auto-registered under Zed's `agent_servers`
# (see `modules/programs/zed.nix`). The adapter bundles its own `claude-code`.
#
# vLLM (`vllm.enable`) runs the official vllm/vllm-openai image under podman with
# the NVIDIA Container Toolkit, NOT nixpkgs' python3Packages.vllm: its CUDA build
# compiles kernels from source for hours with no cache (and was marked broken until
# 2026-12). It is a systemd template, `vllm@<escaped HF id>.service`, never started
# at boot — it claims ~90% of VRAM, so it is started on demand next to ollama. The
# `itera-vllm` helper (and the `iteraVllm` DMS widget wrapping it) lists
# `vllm.models` plus whatever is in the download cache and starts/stops one; a
# polkit rule lets wheel users manage `vllm@*` units without a password. The
# OpenAI-compatible API listens on 127.0.0.1 only. Models are Hugging Face ids, not
# ollama's store: ollama keeps GGUF only, which vLLM dropped from its core.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib.options) mkOption mkEnableOption mkPackageOption;
  inherit (lib.modules) mkIf mkMerge mkDefault;
  inherit (lib.types)
    bool
    enum
    str
    port
    listOf
    ;

  cfg = config.itera.ai;

  nvidiaOn = config.itera.nvidia.enable or false;
  # `auto` resolves to the CUDA build when the GPU battery is present, else CPU.
  accel =
    if cfg.ollama.acceleration == "auto" then
      (if nvidiaOn then "cuda" else "cpu")
    else
      cfg.ollama.acceleration;
  ollamaPackage =
    {
      cpu = pkgs.ollama;
      cuda = pkgs.ollama-cuda;
      rocm = pkgs.ollama-rocm;
      vulkan = pkgs.ollama-vulkan;
    }
    .${accel};

  vllmStateDir = "/var/lib/vllm";
  vllmPort = toString cfg.vllm.port;
  podman = lib.getExe config.virtualisation.podman.package;

  # Runs as root from vllm@.service. The instance name reaches vLLM's argv and any
  # wheel user can pick it through polkit, so it must be a plain `org/name` HF id —
  # never a flag (`-…`) or a local path.
  vllmServe = pkgs.writeShellApplication {
    name = "itera-vllm-serve";
    text = ''
      id=$1
      if ! [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        echo "itera-vllm: '$id' is not a Hugging Face model id (org/name)" >&2
        exit 2
      fi
      exec ${podman} run --rm --replace --name vllm \
        --device nvidia.com/gpu=all --ipc=host \
        -p 127.0.0.1:${vllmPort}:8000 \
        -v ${vllmStateDir}:/root/.cache/huggingface \
        ${lib.escapeShellArg cfg.vllm.image} \
        "$id" --served-model-name "$id" ${lib.escapeShellArgs cfg.vllm.extraArgs}
    '';
  };

  # The widget's whole interface: `status` prints one JSON object; `start ID` and
  # `stop` drive the template unit (passwordless for wheel via the polkit rule).
  vllmTool = pkgs.writeShellApplication {
    name = "itera-vllm";
    runtimeInputs = [
      pkgs.systemd
      pkgs.curl
      pkgs.jq
      pkgs.findutils
      pkgs.gnused
    ];
    text = ''
      configured=${lib.escapeShellArg (builtins.toJSON cfg.vllm.models)}
      case ''${1:-status} in
        start)
          id=''${2:?usage: itera-vllm start ORG/NAME}
          systemctl stop 'vllm@*.service'
          # A failed earlier model would otherwise keep winning `status`.
          systemctl reset-failed 'vllm@*.service' || true
          systemctl start --no-block "vllm@$(systemd-escape "$id").service"
          ;;
        stop)
          systemctl stop 'vllm@*.service'
          ;;
        status)
          unit="" state=inactive
          while read -r u _ active _; do
            [ "$active" = inactive ] && continue
            unit=$u state=$active
            break
          done < <(systemctl list-units 'vllm@*.service' --all --plain --no-legend --no-pager)
          model=""
          if [ -n "$unit" ]; then
            model=$(systemd-escape --unescape --instance "$unit")
            # `active` only means the container runs; it serves once /health answers.
            if [ "$state" = active ] || [ "$state" = activating ]; then
              if curl -sf -m 2 http://127.0.0.1:${vllmPort}/health >/dev/null; then
                state=ready
              else
                state=loading
              fi
            fi
          fi
          # Configured models first, then anything already downloaded (hub/models--org--name).
          cached=$(find ${vllmStateDir}/hub -maxdepth 1 -name 'models--*' -printf '%f\n' 2>/dev/null \
            | sed 's/^models--//; s/--/\//' || true)
          jq -n --arg model "$model" --arg state "$state" --argjson port ${vllmPort} \
            --argjson configured "$configured" --arg cached "$cached" \
            '{ $model, $state, $port,
               models: ($configured + [($cached | split("\n"))[] | select(. != "") | select(. as $c | $configured | index($c) | not)]) }'
          ;;
        *)
          echo "usage: itera-vllm [status | start ORG/NAME | stop]" >&2
          exit 2
          ;;
      esac
    '';
  };
in
{
  options.itera.ai = {
    ollama = {
      enable = mkEnableOption "the ollama local LLM runtime";

      acceleration = mkOption {
        type = enum [
          "auto"
          "cpu"
          "cuda"
          "rocm"
          "vulkan"
        ];
        default = "auto";
        description = ''
          Which ollama build to run. `auto` (the default) picks the `cuda` build
          when {option}`itera.nvidia.enable` is set and the plain `cpu` build
          otherwise. `vulkan` is the generic GPU path for AMD/Intel GPUs without
          ROCm. Selects {option}`services.ollama.package`.
        '';
      };
    };

    openWebui = {
      enable = mkEnableOption "the open-webui chat UI (front-end for ollama)";
    };

    vllm = {
      enable = mkEnableOption ''
        vLLM, run on demand as the official container under podman (NVIDIA GPU
        required). Start a model with `itera-vllm start ORG/NAME` or the
        `iteraVllm` bar widget'';

      image = mkOption {
        type = str;
        default = "docker.io/vllm/vllm-openai:v0.35.0";
        description = ''
          The vLLM container image. Pinned to a release tag so vLLM only changes
          when this is bumped.
        '';
      };

      port = mkOption {
        type = port;
        default = 8000;
        description = "Host port (bound to 127.0.0.1) for vLLM's OpenAI-compatible API.";
      };

      models = mkOption {
        type = listOf str;
        default = [ ];
        example = [
          "Qwen/Qwen3-8B"
          "Qwen/Qwen3-30B-A3B-FP8"
        ];
        description = ''
          Hugging Face model ids (`org/name`) offered by `itera-vllm` and the bar
          widget, alongside anything already in the download cache. A model is
          downloaded into {file}`/var/lib/vllm` on its first start.
        '';
      };

      extraArgs = mkOption {
        type = listOf str;
        default = [ ];
        example = [
          "--gpu-memory-utilization"
          "0.6"
          "--max-model-len"
          "32768"
        ];
        description = "Extra arguments appended to `vllm serve` for every model.";
      };
    };

    claude = {
      enable = mkEnableOption "the Claude Code CLI (`claude`), installed system-wide";

      # The tuios battery swaps in a wrapper (agent teams in tuios panes).
      package = mkPackageOption pkgs "claude-code" { };

      acp.enable = mkOption {
        type = bool;
        default = cfg.claude.enable;
        defaultText = lib.literalExpression "config.itera.ai.claude.enable";
        description = ''
          Whether to install the Claude Code ACP adapter (`claude-agent-acp`),
          which plugs Claude Code into Zed's agent panel over the Agent Client
          Protocol. Defaults to following {option}`itera.ai.claude.enable`. When
          the editor battery (`itera.desktop.editor`) is on it is auto-registered
          under Zed's `agent_servers` (see `modules/programs/zed.nix`). The adapter
          bundles its own `claude-code`, so it works even without
          {option}`itera.ai.claude.enable`.
        '';
      };
    };
  };

  config = mkIf config.itera.enable (mkMerge [
    (mkIf cfg.ollama.enable {
      services.ollama = {
        enable = mkDefault true;
        package = mkDefault ollamaPackage;
      };

      warnings = lib.optional (cfg.ollama.acceleration == "cuda" && !nvidiaOn) (
        "itera.ai.ollama.acceleration = \"cuda\" but itera.nvidia is off — the CUDA "
        + "ollama build will fall back to CPU. Enable itera.nvidia for GPU offload, "
        + "or set acceleration = \"cpu\"."
      );
    })

    (mkIf cfg.vllm.enable {
      assertions = [
        {
          assertion = nvidiaOn && config.itera.nvidia.containerToolkit;
          message = "itera.ai.vllm needs itera.nvidia.enable and itera.nvidia.containerToolkit: the vLLM container runs on the GPU only.";
        }
      ];

      virtualisation.podman.enable = mkDefault true;
      environment.systemPackages = [ vllmTool ];

      systemd.services."vllm@" = {
        description = "vLLM serving %I";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "exec";
          StateDirectory = "vllm";
          # %I: the unescaped instance, i.e. the HF id.
          ExecStart = "${lib.getExe vllmServe} %I";
          ExecStopPost = "${podman} rm -f --ignore vllm";
          TimeoutStopSec = 60;
        };
      };

      # Passwordless start/stop of vllm@* for wheel: the widget's toggle. The
      # instance is validated in itera-vllm-serve before it reaches vLLM.
      security.polkit.enable = mkDefault true;
      security.polkit.extraConfig = ''
        polkit.addRule(function (action, subject) {
          if (action.id == "org.freedesktop.systemd1.manage-units" &&
              /^vllm@.*\.service$/.test(action.lookup("unit") || "") &&
              ["start", "stop", "restart", "reset-failed"].indexOf(action.lookup("verb")) >= 0 &&
              subject.isInGroup("wheel")) {
            return polkit.Result.YES;
          }
        });
      '';
    })

    (mkIf (cfg.vllm.enable && config.itera.desktop.dankMaterialShell.enable) {
      # Registered like iteraUpdate (desktop/update-indicator.nix); the attribute
      # name must match plugin.json's `id`.
      itera.programs.dankMaterialShell.plugins.iteraVllm = {
        src = mkDefault ../../../pkgs/dms-itera-vllm;
        settings = mkDefault {
          command = lib.getExe vllmTool;
          inherit (cfg.vllm) port;
        };
      };
    })

    (mkIf cfg.openWebui.enable {
      services.open-webui.enable = mkDefault true;
    })

    (mkIf cfg.claude.enable {
      environment.systemPackages = [ cfg.claude.package ];
    })

    (mkIf cfg.claude.acp.enable {
      environment.systemPackages = [ pkgs.claude-agent-acp ];
    })
  ]);
}
