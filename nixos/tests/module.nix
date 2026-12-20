{ pkgs ? import <nixpkgs> { }, self }:

let
  package = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
  loopUid = 990;
in
pkgs.testers.runNixOSTest {
  name = "lupin-module";

  # Use KVM when the builder has it. Without KVM, QEMU emulates the CPU.
  # The test is then slower, but it still runs.
  requiredFeatures.kvm = false;

  nodes.machine = { ... }: {
    imports = [ (import ../module.nix { inherit self; }) ];

    networking.hostName = "machine";

    # Loop units run in this user's systemd manager, which needs a fixed uid
    # for its runtime directory.
    users.users.lupin.uid = loopUid;

    services.lupin = {
      enable = true;
      role = "both";
      redis.username = null;
      serve.bind = "127.0.0.1";
      signingKeysDir = "/etc/lupin/keys";
      credentialsFile = "/etc/lupin/credentials.json";
    };

    # The agent needs the command-queue key of this worker. The file name is
    # the worker name. A sibling key exists for another worker; the agent
    # unit must not be able to see it.
    environment.etc."lupin/keys/machine".text = "test-signing-key";
    environment.etc."lupin/keys/other".text = "other-signing-key";

    environment.etc."lupin/github-token".text = "test-github-token";
    environment.etc."lupin/credentials.json".text = builtins.toJSON {
      "silica-ephemera/lupin" = "/etc/lupin/github-token";
    };

    services.redis.servers.lupin = {
      enable = true;
      bind = "127.0.0.1";
      port = 6379;
    };
  };

  testScript = ''
    machine.start()
    machine.wait_for_unit("redis-lupin.service")
    machine.wait_for_open_port(6379)

    machine.wait_for_unit("lupin-agent.service")
    machine.wait_for_unit("lupin-serve.service")
    machine.wait_for_open_port(8788)

    # Add this machine to the fleet, then read the fleet list back.
    machine.succeed("lupin join 127.0.0.1:6379")
    machine.wait_until_succeeds(
        "lupin machines --json | grep -q '\"name\": \"machine\"'"
    )

    machine.succeed("${pkgs.curl}/bin/curl -fsS http://127.0.0.1:8788/")
    machine.succeed("systemctl is-active lupin-agent.service")
    machine.succeed("systemctl is-active lupin-serve.service")

    # The agent loads exactly one signing key, its own. The sibling key stays
    # in the directory and out of the unit. `LoadCredential` prints as
    # unprintable, so read the unit's credential directory instead.
    pid = machine.succeed(
        "systemctl show lupin-agent.service -p MainPID --value"
    ).strip()
    credentials = machine.succeed(
        f"ls /proc/{pid}/root/run/credentials/lupin-agent.service"
    ).split()
    assert credentials == ["machine"], credentials
    key = machine.succeed(
        f"cat /proc/{pid}/root/run/credentials/lupin-agent.service/machine"
    ).strip()
    assert key == "test-signing-key", key

    # The agent keeps the keys directory out of its environment, and it gets
    # the loop user's runtime directory instead of a wrapper path.
    agent_env = machine.succeed(
        "systemctl show lupin-agent.service -p Environment --value"
    )
    assert "LUPIN_CMD_SIGNING_KEYS_DIR" not in agent_env, agent_env
    assert "LUPIN_SYSTEMD_RUN" not in agent_env, agent_env
    assert "XDG_RUNTIME_DIR=/run/user/990" in agent_env, agent_env

    # The module writes no sudo rule for the loop user.
    machine.fail("sudo -u lupin sudo -n -l 2>/dev/null | grep -q NOPASSWD")

    # Lingering starts the loop user's manager at boot, without a login.
    machine.wait_for_unit("user@990.service")
    user_systemctl = "runuser -u lupin -- env XDG_RUNTIME_DIR=/run/user/990 systemctl --user"
    machine.succeed(f"{user_systemctl} is-active delegation-loop.timer")

    # A loop unit starts in the loop user's manager, as the loop user.
    machine.succeed(
        "runuser -u lupin -- env XDG_RUNTIME_DIR=/run/user/990"
        " systemd-run --user --unit=lupin-probe --collect"
        " --working-directory=/var/lib/lupin/code"
        " -- /run/current-system/sw/bin/sleep 300"
    )
    machine.succeed(f"{user_systemctl} is-active lupin-probe.service")
    machine.succeed(f"{user_systemctl} stop lupin-probe.service")
  '';
}
