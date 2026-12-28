# The Lupin fleet module: one systemd service user, the agent, the dashboard,
# the quota timer, and the `fleet-run` timer.
{ self }:
{ config, lib, pkgs, ... }:

let
  cfg = config.services.lupin;

  # The flake's own package, unless the host config overrides it.
  package =
    if cfg.package != null
    then cfg.package
    else self.packages.${pkgs.stdenv.hostPlatform.system}.default;

  isWorker = cfg.role == "worker" || cfg.role == "both";
  isDispatch = cfg.role == "dispatch" || cfg.role == "both";

  fleetConfigPath =
    if cfg.fleetConfig != null then cfg.fleetConfig else "/etc/lupin/fleet.json";

  # `StateDirectory=` takes a name under /var/lib, not an absolute path.
  stateDirectoryName =
    let
      match = builtins.match "/var/lib/([^/]+)" cfg.stateDir;
    in
    if match == null then null else builtins.head match;

  stateDirectory = lib.optionalAttrs (stateDirectoryName != null) {
    StateDirectory = stateDirectoryName;
    StateDirectoryMode = "0750";
  };

  # Every Lupin unit gets the same fleet location and loop directories, so a
  # loop started from `lupin run` and a command handled by `lupin agent` use
  # the same state.
  commonEnvironment = {
    HOME = cfg.stateDir;
    LUPIN_LOOP_STATE_DIR = cfg.stateDir;
    LUPIN_LOOP_CODE_DIR = cfg.codeDir;
    LUPIN_LOOP_USER = cfg.user;
    LUPIN_LOOP_GROUP = cfg.group;
    LUPIN_FLEET_CONFIG = fleetConfigPath;
    LUPIN_BACKEND = "redis";
    LUPIN_REDIS_HOST = cfg.redis.host;
    LUPIN_REDIS_PORT = toString cfg.redis.port;
  }
  // lib.optionalAttrs (cfg.redis.username != null) {
    LUPIN_REDIS_USERNAME = cfg.redis.username;
  }
  // lib.optionalAttrs (cfg.redis.passwordFile != null) {
    LUPIN_LOOP_REDIS_PASSWORD_FILE = toString cfg.redis.passwordFile;
  };

  # The units that sign commands for other workers need the directory.
  # `lupin agent` reads only its own key, as a credential, so a loop unit
  # that runs as the same user cannot see the other workers' keys.
  signingKeysEnvironment = lib.optionalAttrs (cfg.signingKeysDir != null) {
    LUPIN_CMD_SIGNING_KEYS_DIR = toString cfg.signingKeysDir;
  };

  # The Redis password is a systemd credential. No unit gets it in its
  # environment, so it cannot show up in `systemctl show` or `/proc`.
  credentials = lib.optionalAttrs (cfg.redis.passwordFile != null) {
    LoadCredential = [ "redis-password:${toString cfg.redis.passwordFile}" ];
  };

  # The command queue signing keys are read from this directory. Serve and
  # `fleet-run` sign commands for every worker; the agent only needs the key
  # of this worker. Mount the keys read-only for the units that need the
  # whole directory; the service user never writes one.
  signingKeyMount = lib.optionalAttrs (cfg.signingKeysDir != null) {
    BindReadOnlyPaths = [ (toString cfg.signingKeysDir) ];
  };

  # A credential is one file, so the agent's unit sees only its own key.
  # `commands.signing_key_for` reads `$CREDENTIALS_DIRECTORY/<hostName>` when
  # `LUPIN_CMD_SIGNING_KEYS_DIR` is unset.
  agentSigningKeyCredential = lib.optionalAttrs (cfg.signingKeysDir != null) {
    LoadCredential = (credentials.LoadCredential or [ ]) ++ [
      "${config.networking.hostName}:${toString cfg.signingKeysDir}/${config.networking.hostName}"
    ];
  };

  # Loop units run in the loop user's own systemd manager. System services
  # reach it through the runtime directory, which systemd does not set for them.
  loopRuntimeDir = "/run/user/${toString config.users.users.${cfg.user}.uid}";

  controllerEnvironment = {
    XDG_RUNTIME_DIR = loopRuntimeDir;
  }
  // lib.optionalAttrs (cfg.signingKeysDir != null) {
    LUPIN_LOOP_INACCESSIBLE_PATH = toString cfg.signingKeysDir;
  }
  // lib.optionalAttrs (cfg.credentialsFile != null) {
    LUPIN_LOOP_CREDENTIALS_FILE = toString cfg.credentialsFile;
  };

  # A dispatch-only machine does not run loops itself. The dashboard uses
  # this to hide the loop start control.
  dispatchEnvironment = lib.optionalAttrs (cfg.role == "dispatch") {
    LUPIN_LOOP_COORDINATOR_ONLY = "1";
  };

  commonServiceConfig = {
    User = cfg.user;
    Group = cfg.group;
  }
  // stateDirectory
  // credentials;
in
{
  options.services.lupin = {
    enable = lib.mkEnableOption "the Lupin fleet services";

    role = lib.mkOption {
      type = lib.types.enum [ "worker" "dispatch" "both" ];
      default = "worker";
      description = ''
        The job of this machine. A worker runs `lupin agent` and loops. A
        dispatch machine runs `lupin serve` and `fleet-run`. `both` runs
        every service. `both` also gives the signing-key directory to
        `serve`, so a loop unit on that machine can read the whole directory
        through `serve`. Use `worker` and `dispatch` on separate machines
        when the signing keys must stay apart.
      '';
    };

    package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      defaultText = lib.literalExpression "self.packages.\${system}.default";
      example = lib.literalExpression "inputs.lupin.packages.\${pkgs.stdenv.hostPlatform.system}.with-omp";
      description = ''
        The Lupin package. The default is the flake's
        `packages.<system>.default`. It has no Chromium and no `omp`.
        Chromium takes the debrief screenshots. `omp` runs OMP loops.
        To add them, set this option to the flake's
        `packages.<system>.with-chromium`, `packages.<system>.with-omp`, or
        `packages.<system>.with-chromium-and-omp`.
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "lupin";
      description = "The user that runs the Lupin services.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "lupin";
      description = "The group of the Lupin user and of the fleet config file.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/delegation-loop";
      description = "The loop state directory.";
    };

    codeDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/lupin/code";
      description = "The directory with the repository checkouts.";
    };

    redis = {
      host = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "The host name or address of the Redis coordinator.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 6379;
        description = "The TCP port of the Redis coordinator.";
      };

      username = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "The Redis ACL user. Null uses the Redis `default` user.";
      };

      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = ''
          A file that contains the Redis password. The module loads it as the
          systemd credential `redis-password`.
        '';
      };
    };

    fleetConfig = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        A fleet config file (`lupin join` format). The default writes
        `/etc/lupin/fleet.json` from the `redis` options.
      '';
    };

    signingKeysDir = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        A directory with one command-queue signing key for each worker. Each
        file name is a worker name. On a worker, make the directory root-owned
        with mode `0700` and each key file mode `0400`: the agent reads only
        its own key as the systemd credential `<hostName>`. Lupin passes
        `InaccessiblePaths=` for this directory to the loop units it starts.
        Lupin's unit tests check that argument only. Whether systemd hides the
        directory from those units is not verified.
        `lupin serve` and `fleet-run` need the directory and get it read-only,
        so on a dispatch machine `cfg.user` must be able to read it (for
        example, `0750` with a group that has `cfg.user`). `role = "both"`
        gives the directory to `serve`, so a loop on that machine can read it
        through `serve`'s credentials; use `worker` and `dispatch` on separate
        machines when the keys must stay apart.
      '';
    };

    credentialsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        A JSON object that maps a repository name to the path of its GitHub
        token file. The agent, the dashboard, and `fleet-run` read it as
        `LUPIN_LOOP_CREDENTIALS_FILE`.
      '';
    };

    serve = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = isDispatch;
        description = "Run the `lupin serve` dashboard.";
      };

      bind = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = ''
          The address of the dashboard. Use a loopback or tailnet address. Do
          not use `0.0.0.0`.
        '';
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 8788;
        description = "The TCP port of the dashboard.";
      };
    };

    agent = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = isWorker;
        description = "Run the `lupin agent` command-queue service.";
      };
    };

    quota = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Run `lupin quota` on a timer.";
      };

      interval = lib.mkOption {
        type = lib.types.str;
        default = "5min";
        description = "The time between two `lupin quota` runs.";
      };
    };

    fleetRun = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = isDispatch;
        description = "Run `lupin fleet-run` on a timer.";
      };

      schedule = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 00,05,10,15,20:15:00";
        description = "The `OnCalendar` setting of the `delegation-loop` timer.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.serve.bind != "0.0.0.0";
        message = ''
          services.lupin.serve.bind is 0.0.0.0. The dashboard has no
          authentication. Use 127.0.0.1, a tailnet address, or an SSH
          forward.
        '';
      }
      {
        assertion = config.users.users.${cfg.user}.uid != null;
        message = ''
          services.lupin: set users.users.${cfg.user}.uid. Loop units run in
          that user's systemd manager, which needs /run/user/<uid>.
        '';
      }
    ];

    users.groups.${cfg.group} = { };

    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.group;
      home = cfg.stateDir;
      createHome = true;
      description = "Lupin fleet services";
      # The loop user's systemd manager runs loop and timer units with no login.
      linger = true;
    };

    environment.systemPackages = [ package ];

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0750 ${cfg.user} ${cfg.group} -"
      "d ${cfg.codeDir} 0750 ${cfg.user} ${cfg.group} -"
      # `lupin schedule` writes its timer override here. The module links the
      # directory into the user manager's unit path, so a daemon-reload picks it up.
      "d ${cfg.stateDir}/timer-dropin.d 0750 ${cfg.user} ${cfg.group} -"
      "L+ /etc/systemd/user/delegation-loop.timer.d - - - - ${cfg.stateDir}/timer-dropin.d"
    ];

    # When no existing file is given, the module writes the fleet location.
    # The file holds no password.
    environment.etc = lib.mkIf (cfg.fleetConfig == null) {
      "lupin/fleet.json" = {
        text = builtins.toJSON (
          {
            redis_host = cfg.redis.host;
            redis_port = cfg.redis.port;
          }
          // lib.optionalAttrs (cfg.redis.username != null) {
            redis_username = cfg.redis.username;
          }
        );
        mode = "0640";
        user = "root";
        group = cfg.group;
      };
    };

    systemd.services.lupin-agent = lib.mkIf cfg.agent.enable {
      description = "Lupin fleet command agent";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = commonEnvironment // controllerEnvironment;
      serviceConfig = commonServiceConfig // agentSigningKeyCredential // {
        ExecStart = "${package}/bin/lupin agent";
        Restart = "always";
        RestartSec = 5;
      };
    };

    systemd.services.lupin-quota = lib.mkIf cfg.quota.enable {
      description = "Lupin provider quota";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = commonEnvironment;
      serviceConfig = commonServiceConfig // {
        Type = "oneshot";
        ExecStart = "${package}/bin/lupin quota";
      };
    };

    systemd.timers.lupin-quota = lib.mkIf cfg.quota.enable {
      description = "Run `lupin quota` every ${cfg.quota.interval}";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = cfg.quota.interval;
      };
    };

    systemd.services.lupin-serve = lib.mkIf cfg.serve.enable {
      description = "Lupin fleet dashboard";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = commonEnvironment // signingKeysEnvironment // controllerEnvironment // dispatchEnvironment;
      serviceConfig = commonServiceConfig // signingKeyMount // {
        ExecStart = "${package}/bin/lupin serve --bind ${cfg.serve.bind} --port ${toString cfg.serve.port}";
        Restart = "always";
        RestartSec = 5;
      };
    };

    # The dashboard reads `delegation-loop.timer`, and `lupin schedule`,
    # `pause`, and `resume` control that name. Do not rename it. The timer and
    # its service are user units, so the loop user's own manager runs them.
    systemd.user.services.delegation-loop = lib.mkIf cfg.fleetRun.enable {
      description = "Dispatch enabled Lupin loops to fleet workers";
      environment = commonEnvironment // signingKeysEnvironment // controllerEnvironment // dispatchEnvironment;
      serviceConfig = signingKeyMount // credentials // {
        Type = "oneshot";
        ExecStart = "${package}/bin/lupin fleet-run";
      };
    };

    systemd.user.timers.delegation-loop = lib.mkIf cfg.fleetRun.enable {
      description = "Lupin fleet-run schedule";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.fleetRun.schedule;
        Persistent = true;
      };
    };
  };
}
