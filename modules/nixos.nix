inputs:

{
  lib,
  pkgs,
  config,
  ...
}:

let
  cfg = config.determinate;

  # Stronger than mkDefault (1000), weaker than mkForce (50) and the "default override priority"
  # (100).
  mkPreferable = lib.mkOverride 750;

  # The settings configured in this module must be generally settable by users both trusted and
  # untrusted by the Nix daemon. Settings that require being a trusted user belong in the
  # `restrictedSettingsModule` below.
  commonNixSettingsModule =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    lib.mkIf cfg.enable {
      nix.package = inputs.nix.packages."${pkgs.stdenv.system}".default;

      nix.registry.nixpkgs = {
        exact = true;

        from = {
          type = "indirect";
          id = "nixpkgs";
        };

        # NOTE(cole-h): The NixOS module exposes a `flake` option that is a fancy wrapper around
        # setting `to` -- we don't want to clobber this if users have set it on their own
        to = lib.mkIf (config.nix.registry.nixpkgs.flake or null == null) (mkPreferable {
          type = "tarball";
          url = "https://flakehub.com/f/DeterminateSystems/nixpkgs-weekly/0.1";
        });
      };
    };
in
{
  imports = [
    commonNixSettingsModule
  ];

  options.determinate = {
    enable = lib.mkEnableOption "Determinate Nix" // {
      default = true;
    };

    edgeCacheSubstituters = lib.mkOption {
      type = lib.types.nullOr (lib.types.listOf lib.types.str);
      default = null;
      example = [ "https://cache.example.com/" ];
      description = ''
        A list of substituter URLs that Determinate Nixd should treat as edge caches. These URLs are written as the top-level `edgeCacheSubstituters` key in {file}`/etc/determinate/config.json`.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      inputs.self.packages.${pkgs.stdenv.system}.default
    ];

    # NOTE(cole-h): Move the generated nix.conf to /etc/nix/nix.custom.conf, which is included from
    # the Determinate Nixd-managed /etc/nix/nix.conf.
    environment.etc."nix/nix.conf".target = "nix/nix.custom.conf";

    environment.etc."determinate/config.json" = lib.mkIf (cfg.edgeCacheSubstituters != null) {
      text = builtins.toJSON {
        edgeCacheSubstituters = cfg.edgeCacheSubstituters;
      };
    };

    # Determinate Nix starts a Nix daemon for every connection to
    # nix-worker.socket (nix-worker@.service), and runs Determinate Nixd
    # separately (determinate-nixd.service). It doesn't ship the
    # nix-daemon.socket and nix-daemon.service units that the nixpkgs
    # module configures, so we disable those and apply their settings
    # (such as PATH, proxy variables and scheduling) to our units.
    systemd =
      let
        nixDaemonCfg = config.systemd.services.nix-daemon;

        # The nixpkgs module computes PATH from `path`.
        nixDaemonEnvironment = lib.filterAttrs (n: _: n != "PATH") nixDaemonCfg.environment;

        loggerSocket = "/nix/var/determinate/determinate-nixd-logger.socket";

        requiresMountsFor = [
          "/nix/store"
          "/nix/var/determinate"
        ];
      in
      {
        services.nix-daemon.enable = false;
        sockets.nix-daemon.enable = false;

        sockets.nix-worker.wantedBy = [ "sockets.target" ];

        services."nix-worker@" = {
          inherit (nixDaemonCfg) path;
          environment = nixDaemonEnvironment;

          serviceConfig =
            lib.filterAttrs (
              n: _:
              lib.elem n [
                "CPUSchedulingPolicy"
                "IOSchedulingClass"
                "IOSchedulingPriority"
              ]
            ) nixDaemonCfg.serviceConfig
            // {
              ExecStart = [
                ""
                "@${config.nix.package}/bin/nix nix daemon --for-socket-activation --option json-log-path ${loggerSocket}"
              ];
              LimitSTACK = mkPreferable "64M";
            };

          # Determinate Nixd writes nix.conf before notifying systemd
          # that it's ready.
          wants = [
            "determinate-nixd.service"
            "determinate-nixd-logger.socket"
          ];
          after = [
            "determinate-nixd.service"
            "determinate-nixd-logger.socket"
          ];

          # Don't kill running connections (and their builds) when the
          # configuration changes.
          restartIfChanged = false;
        };

        services.determinate-nixd = {
          description = "Determinate Nixd";
          wantedBy = [ "multi-user.target" ];

          inherit (nixDaemonCfg) path;
          environment = nixDaemonEnvironment;

          unitConfig.RequiresMountsFor = requiresMountsFor;

          serviceConfig = {
            Type = "notify";
            ExecStart = "@${
              inputs.self.packages.${pkgs.stdenv.system}.default
            }/bin/determinate-nixd determinate-nixd --nix-bin ${config.nix.package}/bin daemon";
          };

          restartTriggers = lib.optional (
            cfg.edgeCacheSubstituters != null
          ) config.environment.etc."determinate/config.json".source;

          # Restart rather than stop and start, so that its sockets keep
          # listening.
          stopIfChanged = false;
        };

        sockets.determinate-nixd = {
          description = "Determinate Nixd Daemon Socket";
          wantedBy = [ "sockets.target" ];
          before = [ "multi-user.target" ];
          unitConfig.RequiresMountsFor = requiresMountsFor;
          socketConfig = {
            FileDescriptorName = "determinate-nixd.socket";
            ListenStream = "/nix/var/determinate/determinate-nixd.socket";
            DirectoryMode = "0755";
          };
        };

        # The socket that the Nix daemons log to (`json-log-path`). It's a
        # socket unit so that it exists even while Determinate Nixd isn't
        # running: otherwise, Nix would create a regular file there.
        sockets.determinate-nixd-logger = {
          description = "Determinate Nixd Logger Socket";
          wantedBy = [ "sockets.target" ];
          before = [ "multi-user.target" ];
          unitConfig.RequiresMountsFor = requiresMountsFor;
          socketConfig = {
            Service = "determinate-nixd.service";
            FileDescriptorName = "determinate-nixd-logger.socket";
            ListenStream = loggerSocket;
            SocketMode = "0600";
            DirectoryMode = "0755";
          };
        };
      };

  };
}
