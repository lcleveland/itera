# Boot test for itera's desktop batteries.
#
# The `desktop-eval` check proves the module wiring statically; this proves the
# result actually boots and that DankMaterialShell's greetd greeter comes up as
# the login manager. We don't drive a full graphical login (that needs a GPU/seat
# the headless test VM lacks) — we assert greetd starts at boot and that its
# generated config launches the `dms-greeter` rendered under mango.
#
# The shared harness (tests/default.nix) already imports
# `self.nixosModules.default`, declares the `test` user, and sets
# `hjem.users.test.enable = true`. The desktop is opt-out (on with `itera.enable`),
# so we just flip that on. We intentionally LEAVE itera.hardening on (its default)
# so this test exercises the desktop wiring *with* nix-mineral active — the README
# caveat warns hardening can interfere with a graphical stack, and this is where
# we'd catch it. Force the hostname to avoid the mkDefault collision the core-boot
# test documents.
{
  nodes.machine =
    { lib, ... }:
    {
      itera.enable = true;
      # Not a default — turned on so /etc/mpv/mpv.conf is generated and mpv is
      # made to parse it below.
      itera.desktop.videoPlayer.hardwareDecoding = true;
      networking.hostName = lib.mkForce "machine";
    };

  testScript = ''
    import re

    start_all()
    machine.wait_for_unit("multi-user.target")

    # The DMS greeter drives greetd; it must come up at boot.
    machine.wait_for_unit("greetd.service")
    machine.succeed("systemctl is-active greetd.service")
    # preStart wrote the greeter's settings (itera's keys merged in), owned by
    # the greeter so it can read them. Retried: with no GPU the greeter exits,
    # greetd restarts, and each preStart briefly removes settings.json.
    machine.wait_until_succeeds("grep -q '\"configVersion\":' /var/lib/dms-greeter/settings.json && test \"$(stat -c %U /var/lib/dms-greeter/settings.json)\" = greeter", timeout=60)

    # greetd is configured to launch the dms-greeter script.
    greetd_unit = machine.succeed("systemctl cat greetd.service")
    config_match = re.search(r'--config (\S+greetd\.toml)', greetd_unit)
    assert config_match is not None, greetd_unit

    greetd_config = machine.succeed(f"cat {config_match.group(1)}")
    assert "dms-greeter" in greetd_config, greetd_config

    # …and that greeter renders DankMaterialShell under the mango compositor.
    # greetd's command is the dank-greeter session wrapper, which puts the
    # compositor on PATH and invokes the dms-greeter binary with `--command mango`
    # (Quickshell and its UI are embedded in the binary as dux-qt-runtime, so there is
    # no quickshell or /share/quickshell/dms store path to grep for anymore).
    script_match = re.search(r'command\s*=\s*"([^"]+/bin/dms-greeter-session)"', greetd_config)
    assert script_match is not None, greetd_config

    script = machine.succeed(f"cat {script_match.group(1)}")
    assert "mango" in script, script

    # The video battery, on the booted system rather than only in the evaluated
    # config. The system mpv.conf is the interesting half: mpv REJECTS a config
    # file with an option it does not know, so a bad key here would break every
    # launch for every user — and nothing but a real run would catch it. The node
    # opts into hardware decoding purely to make that file exist (it is off by
    # default, and in a VM with no GPU mpv just falls back to software).
    machine.succeed("test -e /etc/mpv/mpv.conf")
    machine.succeed("grep -q '^hwdec=auto$' /etc/mpv/mpv.conf")

    # And mpv actually runs, reading that config file as it starts. `--vo=null`
    # because the test VM is headless; the point is that mpv accepts its own
    # generated config and decodes frames, not what it draws them on.
    machine.succeed(
        "mpv --no-audio --vo=null --frames=2 "
        "'av://lavfi:testsrc=size=64x48:rate=5:duration=1' >/dev/null"
    )
  '';
}
