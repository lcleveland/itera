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
# `itera-vllm` helper (and the `iteraVllm` DMS widget wrapping it) searches
# Hugging Face, downloads a model (`vllm-download@<id>`), lists `vllm.models` plus
# the download cache and starts/stops one; a polkit rule lets wheel users manage
# `vllm@*` and `vllm-download@*` units without a password. The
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

  # Both root units take their instance from a wheel user (polkit), and it reaches
  # vLLM's / hf's argv, so it must be a plain `org/name` HF id — never a flag or path.
  checkId = ''
    id=$1
    if ! [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      echo "itera-vllm: '$id' is not a Hugging Face model id (org/name)" >&2
      exit 2
    fi
  '';

  # vllm@.service: serve one model.
  vllmServe = pkgs.writeShellApplication {
    name = "itera-vllm-serve";
    text = checkId + ''
      exec ${podman} run --rm --replace --name vllm \
        --device nvidia.com/gpu=all --ipc=host \
        -p 127.0.0.1:${vllmPort}:8000 \
        -v ${vllmStateDir}:/root/.cache/huggingface \
        ${lib.escapeShellArg cfg.vllm.image} \
        "$id" --served-model-name "$id" ${lib.escapeShellArgs cfg.vllm.extraArgs}
    '';
  };

  # vllm-delete@.service: remove a model from that cache. huggingface-hub keeps
  # big files once in the shared hub/blobs/ and links models to them, so only
  # `hf cache rm` frees the space; the rm catches a partial download it skips. The
  # id check above keeps that path inside hub/.
  vllmDelete = pkgs.writeShellApplication {
    name = "itera-vllm-delete";
    runtimeInputs = [ pkgs.python3Packages.huggingface-hub ];
    text = checkId + ''
      HF_HOME=${vllmStateDir} hf cache rm "model/$id" --yes || true
      rm -rf -- "${vllmStateDir}/hub/models--''${id//\//--}"
    '';
  };

  # vllm-download@.service: fetch a model into the same cache the container reads
  # (HF_HOME/hub), skipping formats vLLM never loads.
  vllmDownload = pkgs.writeShellApplication {
    name = "itera-vllm-download";
    runtimeInputs = [ pkgs.python3Packages.huggingface-hub ];
    text = checkId + ''
      export HF_HOME=${vllmStateDir}
      exec hf download "$id" \
        --exclude '*.gguf' --exclude '*.pth' --exclude 'original/*' \
        --exclude '*.onnx' --exclude '*.msgpack' --exclude '*.h5'
    '';
  };

  # The widget's whole interface. `status` and `search` print one JSON object each;
  # `start`, `stop` and `download` drive the root units (passwordless for wheel via
  # the polkit rule).
  vllmTool = pkgs.writeShellApplication {
    name = "itera-vllm";
    runtimeInputs = [
      pkgs.systemd
      pkgs.curl
      pkgs.jq
      pkgs.findutils
      pkgs.gnused
      pkgs.gawk
      pkgs.coreutils
    ];
    text = ''
      # Bytes a model holds: its own files (incl. *.incomplete partials) plus the
      # shared hub/blobs/ files its links resolve to, each counted once.
      model_bytes() {
        find "${vllmStateDir}/hub/models--''${1//\//--}" \( -type f -o -type l \) -print0 2>/dev/null \
          | xargs -0r readlink -fz -- | sort -zu | xargs -0r stat -c %s -- 2>/dev/null \
          | awk '{ s += $1 } END { print s + 0 }'
      }
      # One unit per systemctl call: polkit denies a batched request (several
      # units, or a glob matching several), which the per-unit rule cannot match.
      stop_units() {
        local u
        while read -r u _; do
          systemctl stop "$u"
          systemctl reset-failed "$u" 2>/dev/null || true
        done < <(systemctl list-units "$1" --all --plain --no-legend --no-pager)
      }
      configured=${lib.escapeShellArg (builtins.toJSON cfg.vllm.models)}
      usage="usage: itera-vllm [status | search QUERY [--all] | download ORG/NAME | cancel ORG/NAME | delete ORG/NAME | start ORG/NAME | stop]"
      case ''${1:-status} in
        start)
          id=''${2:?$usage}
          # Also clears a failed earlier model, which would keep winning `status`.
          stop_units 'vllm@*.service'
          systemctl start --no-block "vllm@$(systemd-escape "$id").service"
          ;;
        stop)
          # Resets too: podman exits non-zero when stopped, which is not a failure.
          stop_units 'vllm@*.service'

          ;;
        download)
          id=''${2:?$usage}
          unit="vllm-download@$(systemd-escape "$id").service"
          systemctl reset-failed "$unit" 2>/dev/null || true
          systemctl start --no-block "$unit"
          ;;
        delete)
          id=''${2:?$usage}
          inst=$(systemd-escape "$id")
          # Never delete under a running download or server.
          stop_units "vllm-download@$inst.service"
          stop_units "vllm@$inst.service"
          systemctl start "vllm-delete@$inst.service"
          ;;
        cancel)
          id=''${2:?$usage}
          systemctl stop "vllm-download@$(systemd-escape "$id").service"
          ;;
        search)
          q=''${2:?$usage}
          # Only models whose weights fit the GPU, unless --all. Read from the
          # driver each time (largest single GPU, MiB), never configured. Fit =
          # weights <= 80% of it: vLLM claims 90% by default and the KV cache needs
          # the rest. 0 (no GPU found) disables the filter.
          vram=$(${config.hardware.nvidia.package.bin}/bin/nvidia-smi --query-gpu=memory.total \
            --format=csv,noheader,nounits 2>/dev/null | sort -n | tail -1) || true
          budget=$(( ''${vram:-0} * 1048576 * 8 / 10 ))
          [ "''${3:-}" = --all ] && budget=0
          # Chat models, most downloaded first: text-generation, plus the
          # multimodal image-text-to-text that vLLM also serves (e.g. Qwen4). Only
          # repos with safetensors weights (what vLLM loads) that are not
          # Apple-only MLX builds (not always tagged, so the name counts too); GGUF
          # and custom formats have no safetensors.
          # Filtered here, not by the API, so fetch 100: GGUF repos crowd the top.
          # safetensors.parameters counts parameters per dtype, and HF counts packed
          # 4-bit weights (AWQ/GPTQ in I32, NVFP4 in U8) as logical parameters, so
          # those are half a byte each.
          # shortcut: 8-bit packed into I32 (rare GPTQ-8) shows at half its size; fetch
          # each repo's file sizes if that matters.
          curl -fsS -m 15 -G https://huggingface.co/api/models \
            --data-urlencode "search=$q" -d sort=downloads -d limit=100 \
            -d 'expand[]=downloads' -d 'expand[]=safetensors' -d 'expand[]=tags' -d 'expand[]=pipeline_tag' \
            | jq -c --argjson vram "''${vram:-0}" --argjson budget "$budget" '
                def width: if test("^(F64|I64|U64)$") then 8
                  elif . == "F32" then 4
                  elif test("^(I32|U32|U8)$") then 0.5
                  elif test("^(F8|I8)") then 1
                  else 2 end;
                { results: [.[]
                  | select(.safetensors != null
                      and (.pipeline_tag == "text-generation" or .pipeline_tag == "image-text-to-text")
                      and ((.tags // []) | index("mlx") | not)
                      and (.id | test("mlx"; "i") | not))
                  | { id, downloads,
                      bytes: ((.safetensors.parameters // {}) | to_entries | map(.value * (.key | width)) | add // 0) }
                  | select($budget == 0 or .bytes <= $budget)
                ][:15], vramBytes: ($vram * 1048576), budgetBytes: $budget }'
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
            # `activating` is ExecStartPre pulling the image; `active` means the
            # container runs, and it serves once /health answers.
            if [ "$state" = activating ]; then
              state=pulling
            elif [ "$state" = active ]; then
              if curl -sf -m 2 http://127.0.0.1:${vllmPort}/health >/dev/null; then
                state=ready
              else
                state=loading
              fi
            fi
          fi
          # Downloads: running or failed (a finished one is inactive and just
          # shows up in the cache). bytes = what has landed so far.
          downloads='[]'
          while read -r u _ active _; do
            [ "$active" = inactive ] && continue
            id=$(systemd-escape --unescape --instance "$u")
            bytes=$(model_bytes "$id")
            downloads=$(jq -c --arg id "$id" --arg state "$active" --argjson bytes "''${bytes:-0}" \
              '. + [{ $id, $state, $bytes }]' <<<"$downloads")
          done < <(systemctl list-units 'vllm-download@*.service' --all --plain --no-legend --no-pager)
          # Configured models first, then anything downloaded (hub/models--org--name),
          # minus what is still downloading.
          cached=$(find ${vllmStateDir}/hub -maxdepth 1 -name 'models--*' -printf '%f\n' 2>/dev/null \
            | sed 's/^models--//; s/--/\//' || true)
          sizes='{}'
          while read -r c; do
            [ -n "$c" ] || continue
            b=$(model_bytes "$c")
            sizes=$(jq -c --arg id "$c" --argjson b "''${b:-0}" '. + { ($id): $b }' <<<"$sizes")
          done <<<"$cached"
          jq -n --arg model "$model" --arg state "$state" --argjson port ${vllmPort} \
            --argjson configured "$configured" --arg cached "$cached" --argjson downloads "$downloads" --argjson sizes "$sizes" \
            '($downloads | map(.id)) as $busy
             | { $model, $state, $port, $downloads, $sizes,
                 models: ($configured + [($cached | split("\n"))[] | select(. != "")
                          | select(. as $c | ($configured | index($c) | not) and ($busy | index($c) | not))]) }'
          ;;
        *)
          echo "$usage" >&2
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

      systemd.services = {
        "vllm@" = {
          description = "vLLM serving %I";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig = {
            Type = "exec";
            StateDirectory = "vllm";
            # The first start pulls a ~10 GB image. Doing it here keeps the unit
            # `activating` meanwhile, so status can say "pulling".
            ExecStartPre = "${pkgs.writeShellScript "itera-vllm-pull" ''
              ${podman} image exists ${lib.escapeShellArg cfg.vllm.image} || ${podman} pull ${lib.escapeShellArg cfg.vllm.image}
            ''}";
            TimeoutStartSec = "infinity";
            # %I: the unescaped instance, i.e. the HF id.
            ExecStart = "${lib.getExe vllmServe} %I";
            ExecStopPost = "${podman} rm -f --ignore vllm";
            TimeoutStopSec = 60;
          };
        };

        "vllm-download@" = {
          description = "Download %I for vLLM";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig = {
            Type = "exec";
            StateDirectory = "vllm";
            ExecStart = "${lib.getExe vllmDownload} %I";
          };
        };

        "vllm-delete@" = {
          description = "Delete %I from the vLLM cache";
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "vllm";
            ExecStart = "${lib.getExe vllmDelete} %I";
          };
        };
      };

      # Passwordless start/stop of vllm@*, vllm-download@* and vllm-delete@* for wheel: the widget. The
      # instance is validated in each unit's script before it is used.
      security.polkit.enable = mkDefault true;
      security.polkit.extraConfig = ''
        polkit.addRule(function (action, subject) {
          if (action.id == "org.freedesktop.systemd1.manage-units" &&
              /^vllm(-download|-delete)?@.*\.service$/.test(action.lookup("unit") || "") &&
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
