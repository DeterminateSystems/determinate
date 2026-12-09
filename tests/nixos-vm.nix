# Test the NixOS module: Determinate Nixd runs as determinate-nixd.service,
# and systemd starts a Nix daemon for every connection to nix-worker.socket.
# Also test switching to this from the previous layout, in which Determinate
# Nixd ran as nix-daemon.service and ran the Nix daemon itself.
{ inputs }:

{
  name = "determinate-nixos";

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      imports = [ inputs.determinate.nixosModules.default ];

      virtualisation.memorySize = 3072;

      users.users.alice.isNormalUser = true;
      environment.systemPackages = [
        pkgs.jq
        pkgs.curl
      ];

      # Determinate Nixd's environment is taken from nix-daemon.service.
      systemd.services.nix-daemon.environment.DETSYS_IDS_TELEMETRY = "disabled";

      nix.settings.use-cgroups = true;
      nix.settings.substituters = lib.mkForce [ ];
      nix.settings.substitute = false;
      nix.extraOptions = ''
        extra-experimental-features = auto-allocate-uids cgroups
        auto-allocate-uids = true
        extra-system-features = uid-range
      '';

      # The sandbox's /bin/sh has no `sleep`, so use the one from coreutils.
      environment.etc."test-build.nix".text = ''
        { salt, seconds }:
        let
          coreutils = builtins.storePath "${pkgs.coreutils}";
        in
        derivation {
          name = "test-build";
          system = builtins.currentSystem;
          builder = "/bin/sh";
          args = [ "-c" "echo ''${salt}; ''${coreutils}/bin/sleep ''${toString seconds}; echo done > $out" ];
          requiredSystemFeatures = [ "uid-range" ];
        }
      '';

      # The layout of earlier versions of this module, with the last
      # Determinate Nixd that ran the Nix daemon itself.
      specialisation.old-layout.configuration =
        let
          determinateNixd = pkgs.runCommand "determinate-nixd" { } ''
            install -D -m 755 ${inputs.determinate-nixd-supervising} $out/bin/determinate-nixd
          '';
        in
        {
          systemd.services.nix-daemon = {
            enable = lib.mkForce true;
            serviceConfig = {
              ExecStart = [
                ""
                "@${determinateNixd}/bin/determinate-nixd determinate-nixd --nix-bin ${config.nix.package}/bin daemon"
              ];
              KillMode = "process";
              LimitSTACK = "64M";
            };
          };
          # Nix no longer ships this unit.
          systemd.sockets.nix-daemon = {
            enable = lib.mkForce true;
            listenStreams = [ "/nix/var/nix/daemon-socket/socket" ];
            socketConfig.FileDescriptorName = "nix-daemon.socket";
          };
          systemd.sockets.determinate-nixd.socketConfig.Service = "nix-daemon.service";
          systemd.sockets.nix-worker.enable = false;
          systemd.services.determinate-nixd.enable = false;
          systemd.sockets.determinate-nixd-logger.enable = false;
        };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("determinate-nixd.service")

    nixd_socket = "/nix/var/determinate/determinate-nixd.socket"
    logger_socket = "/nix/var/determinate/determinate-nixd-logger.socket"
    # Only one build runs at a time, and finished builds' cgroups are removed.
    find_build = "find /sys/fs/cgroup/system.slice -mindepth 1 -maxdepth 3 -type d -name 'nix-build@*'"

    def start_build(name, seconds):
        """Start a build as alice in the background, and return its cgroup."""
        # In a separate unit, so that it outlives this command.
        machine.succeed(
            f"systemd-run --uid=alice --collect --unit=build-{name} --setenv=PATH=/run/current-system/sw/bin --setenv=HOME=/home/alice"
            f" sh -c 'nix build --no-link --print-out-paths --file /etc/test-build.nix --argstr salt {name} --arg seconds {seconds}"
            f" > /tmp/build-{name}.out 2> /tmp/build-{name}.err; echo $? > /tmp/build-{name}.status'"
        )
        machine.wait_until_succeeds(f"{find_build} | grep -q . || [ -e /tmp/build-{name}.status ]", timeout=60)
        machine.succeed(f"{find_build} | grep -q . || (cat /tmp/build-{name}.err >&2; false)")
        return machine.succeed(f"{find_build} | head -1").strip()

    def wait_for_build(name):
        machine.wait_until_succeeds(f"[ -e /tmp/build-{name}.status ]", timeout=120)
        machine.succeed(f"cat /tmp/build-{name}.err >&2; [ $(cat /tmp/build-{name}.status) = 0 ]")
        return machine.succeed(f"tail -1 /tmp/build-{name}.out").strip()

    def main_pid(unit):
        return machine.succeed(f"systemctl show -p MainPID --value {unit}").strip()

    with subtest("Determinate Nixd runs without a Nix daemon"):
        machine.succeed("[ \"$(systemctl show -p Type --value determinate-nixd.service)\" = notify ]")
        machine.succeed("grep -q 'include nix.custom.conf' /etc/nix/nix.conf")
        machine.succeed(f"[ -S {logger_socket} ]")
        machine.fail(f"pgrep -P {main_pid('determinate-nixd.service')}")
        machine.succeed("systemctl is-active nix-worker.socket")
        machine.fail("systemctl is-active nix-daemon.socket")
        machine.succeed(f"curl -sf --unix-socket {nixd_socket} http://localhost/info >&2")

    with subtest("builds get cgroup controllers and report to Determinate Nixd"):
        machine.succeed(f"(curl -sN --unix-socket {nixd_socket} http://localhost/events > /tmp/events 2>&1) &")
        build = start_build("a", 10)
        assert "/nix-worker@" in build, build
        machine.succeed(f"[ -n \"$(cat '{build}/cgroup.procs')\" ]")
        machine.succeed(f"[ -e '{build}/memory.peak' ] && [ -e '{build}/io.stat' ] && grep -q oom_kill '{build}/memory.events'")
        out = wait_for_build("a")
        machine.wait_until_succeeds(f"grep BuiltPathResponseEventV1 /tmp/events | grep -q {out}", timeout=30)
        machine.succeed(f"[ -S {logger_socket} ]")

    with subtest("configuration changes apply to new connections"):
        pid = main_pid("determinate-nixd.service")
        machine.succeed("su alice -c 'nix store info --store daemon --json' | jq -e '.trusted == false'")
        machine.succeed("cp --remove-destination \"$(readlink -f /etc/nix/nix.custom.conf)\" /etc/nix/nix.custom.conf")
        machine.succeed("chmod 644 /etc/nix/nix.custom.conf && echo 'trusted-users = root alice' >> /etc/nix/nix.custom.conf")
        machine.succeed("su alice -c 'nix store info --store daemon --json' | jq -e '.trusted == true'")
        assert main_pid("determinate-nixd.service") == pid, "Determinate Nixd was restarted"
        machine.succeed("ln -sf /etc/static/nix/nix.custom.conf /etc/nix/nix.custom.conf")

    with subtest("restarting Determinate Nixd doesn't affect running builds"):
        build = start_build("b", 20)
        machine.succeed("systemctl restart determinate-nixd.service")
        machine.succeed(f"[ -n \"$(cat '{build}/cgroup.procs')\" ]")
        machine.succeed("su alice -c 'nix store info --store daemon'")
        wait_for_build("b")
        machine.succeed(f"[ -S {logger_socket} ]")

    with subtest("switching from the old layout during a build"):
        machine.succeed("/run/current-system/specialisation/old-layout/bin/switch-to-configuration test")
        machine.succeed("systemctl is-active nix-daemon.socket")
        # `is-active` succeeds if any of the units is active.
        machine.fail("systemctl is-active nix-worker.socket determinate-nixd.service")
        build = start_build("c", 20)
        assert "/nix-daemon.service/" in build, build
        # Keep connecting during the switch.
        machine.succeed("(while true; do timeout 10 su alice -c 'nix store info --store daemon' || true; done) > /dev/null 2>&1 & echo $! > /tmp/clients.pid")
        machine.succeed("/run/booted-system/bin/switch-to-configuration test")
        machine.succeed("kill $(cat /tmp/clients.pid)")
        machine.fail("systemctl is-active nix-daemon.socket nix-daemon.service")
        for unit in ["nix-worker.socket", "determinate-nixd.service", "determinate-nixd.socket", "determinate-nixd-logger.socket"]:
            machine.succeed(f"systemctl is-active {unit}")
        machine.succeed(f"[ -S {logger_socket} ]")
        machine.succeed("timeout 10 su alice -c 'nix store info --store daemon'")
        machine.succeed(f"curl -sf --max-time 10 --unix-socket {nixd_socket} http://localhost/info >&2")
        # The build in the old daemon keeps running.
        machine.succeed(f"[ -n \"$(cat '{build}/cgroup.procs')\" ]")
        wait_for_build("c")
        build = start_build("d", 1)
        assert "/nix-worker@" in build, build
        wait_for_build("d")

    with subtest("Determinate Nixd refuses to run with the old units"):
        # As if only the Determinate Nixd binary had been upgraded. (systemd
        # refuses to start a socket while its service is running.)
        machine.succeed("systemctl stop determinate-nixd.service")
        machine.succeed(
            "printf '[Socket]\\nListenStream=/run/old-nix-daemon-socket\\nFileDescriptorName=nix-daemon.socket\\nService=determinate-nixd.service\\n'"
            " > /run/systemd/system/old-nix-daemon.socket"
        )
        machine.succeed("systemctl daemon-reload && systemctl start old-nix-daemon.socket")
        machine.fail("systemctl start determinate-nixd.service")
        machine.succeed("journalctl -u determinate-nixd.service | grep -q 'older version of Determinate Nix'")
  '';
}
