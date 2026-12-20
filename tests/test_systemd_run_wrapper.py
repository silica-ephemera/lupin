"""Argument checks of the loop `systemd-run` wrapper in nixos/module.nix.

The test copies the script text out of the module, replaces each Nix
value with a test path, and runs it. `systemd-run` is a stub that prints
its arguments. No sudo and no systemd run here.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path

import pytest

from lupin import loop_runtime

MODULE = Path(__file__).resolve().parents[1] / "nixos" / "module.nix"
STATE_DIR = "/var/lib/delegation-loop"
HEAD = "systemdRunWrapper = pkgs.writeShellScript \"lupin-systemd-run\" ''\n"


def _wrapper_body() -> str:
    text = MODULE.read_text(encoding="utf-8")
    start = text.index(HEAD) + len(HEAD)
    end = text.index("\n  '';", start)
    return text[start : end + 1]


def _render(body: str, values: dict[str, str]) -> str:
    # Nix writes a literal `${` as `''${`. Keep that out of the way first.
    body = body.replace("''${", "\0")
    # The credential lines hold `lib.escapeShellArg` values. The tests use none.
    body = re.sub(r"\$\{lib\.escapeShellArg \(.*?\)\}", "''", body)
    for name, value in values.items():
        body = body.replace("${" + name + "}", value)
    return body.replace("\0", "${")


@pytest.fixture
def wrapper(tmp_path: Path):
    stub = tmp_path / "systemd" / "bin"
    stub.mkdir(parents=True)
    (stub / "systemd-run").write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
    (stub / "systemd-run").chmod(0o755)

    # macOS realpath has no -m flag. A Python shim gives the same result.
    coreutils = tmp_path / "coreutils" / "bin"
    coreutils.mkdir(parents=True)
    shim = coreutils / "realpath"
    shim.write_text(
        "#!/bin/sh\n"
        f"exec '{sys.executable}' -c "
        "'import os, sys; print(os.path.realpath(sys.argv[-1]))' \"$@\"\n"
    )
    shim.chmod(0o755)

    code = tmp_path / "code"
    code.mkdir()
    package = tmp_path / "package"
    values = {
        "pkgs.systemd": str(tmp_path / "systemd"),
        "pkgs.coreutils": str(tmp_path / "coreutils"),
        "pkgs.jq": str(tmp_path / "jq"),
        "package": str(package),
        "cfg.user": "lupin",
        "cfg.group": "lupin",
        "cfg.stateDir": STATE_DIR,
        "cfg.codeDir": str(code),
    }
    script = tmp_path / "lupin-systemd-run"
    script.write_text(_render(_wrapper_body(), values))
    script.chmod(0o755)
    lupin = str(package / "bin" / "lupin")

    def run(args: list[str]) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", str(script), *args],
            capture_output=True,
            text=True,
            env={**os.environ, "PATH": os.environ.get("PATH", "/usr/bin:/bin")},
            check=False,
        )

    return run, lupin, str(code / "widgets")


def _valid(lupin: str, workdir: str) -> list[str]:
    return [
        "--unit=lupin-widgets-loop",
        "--collect",
        "--uid=lupin",
        "--gid=lupin",
        "--property=KillMode=control-group",
        f"--setenv=HOME={STATE_DIR}",
        "--setenv=LUPIN_LOOP_USER=lupin",
        f"--setenv=LUPIN_EXECUTABLE={lupin}",
        "--setenv=PATH=/usr/bin:/bin",
        f"--working-directory={workdir}",
        "--",
        lupin,
        "loop",
        "worker",
    ]


def _before_separator(args: list[str], extra: list[str]) -> list[str]:
    # Options go before `--`. Anything after it is part of the command.
    cut = args.index("--")
    return args[:cut] + extra + args[cut:]


def _replace(args: list[str], old: str, new: list[str]) -> list[str]:
    return [item for arg in args for item in (new if arg == old else [arg])]


def _after_separator_first(args: list[str], extra: str) -> list[str]:
    # The first word after `--` must be the Lupin command.
    cut = args.index("--") + 1
    return args[:cut] + [extra] + args[cut:]


def test_valid_loop_start_reaches_systemd_run_with_uid_set(wrapper):
    run, lupin, workdir = wrapper
    result = run(_valid(lupin, workdir))

    assert result.returncode == 0, result.stderr
    assert "--uid=lupin" in result.stdout.splitlines()
    assert "--setenv=PATH=/usr/bin:/bin" in result.stdout.splitlines()


@pytest.mark.parametrize(
    ("change", "message"),
    [
        (lambda a, lupin: [x for x in a if not x.startswith("--uid=")], "need exactly one --uid=lupin"),
        (lambda a, lupin: _before_separator(a, ["--uid=lupin"]), "need exactly one --uid=lupin"),
        (lambda a, lupin: [("--uid=root" if x == "--uid=lupin" else x) for x in a], "refusing --uid"),
        (lambda a, lupin: [x for x in a if not x.startswith("--gid=")], "need exactly one --gid=lupin"),
        (lambda a, lupin: _before_separator(a, ["--gid=lupin"]), "need exactly one --gid=lupin"),
        (
            lambda a, lupin: _before_separator(a, ["--setenv=LUPIN_HERDR_BIN=/tmp/evil/herdr"]),
            "refusing setenv: LUPIN_HERDR_BIN",
        ),
        (
            lambda a, lupin: _before_separator(a, ["--setenv=LUPIN_EXECUTABLE=/tmp/evil/lupin"]),
            "refusing LUPIN_EXECUTABLE",
        ),
        (lambda a, lupin: _before_separator(a, ["--setenv=HOME=/tmp/evil"]), "refusing HOME"),
        (lambda a, lupin: _before_separator(a, ["--setenv=FOO=bar"]), "refusing setenv: FOO"),
        (lambda a, lupin: _before_separator(a, ["--setenv=LD_PRELOAD=/tmp/evil.so"]), "refusing setenv: LD_PRELOAD"),
        (lambda a, lupin: _before_separator(a, ["--setenv=PYTHONPATH=/tmp/evil"]), "refusing setenv: PYTHONPATH"),
        (lambda a, lupin: _before_separator(a, ["--property=User=root"]), "refusing property: User"),
        (lambda a, lupin: _before_separator(a, ["--property=Group=root"]), "refusing property: Group"),
        (lambda a, lupin: [("--uid=0" if x == "--uid=lupin" else x) for x in a], "refusing --uid"),
        (lambda a, lupin: _replace(a, "--uid=lupin", ["--uid", "root"]), "refusing argument: --uid"),
        (lambda a, lupin: _after_separator_first(a, "--uid=root"), "command must be"),
    ],
    ids=[
        "missing-uid",
        "duplicate-uid",
        "uid-root",
        "missing-gid",
        "duplicate-gid",
        "setenv-herdr-bin",
        "setenv-executable-elsewhere",
        "setenv-home-elsewhere",
        "setenv-unknown-name",
        "setenv-ld-preload",
        "setenv-pythonpath",
        "property-user-root",
        "property-group",
        "uid-zero",
        "uid-space-separated",
        "uid-root-as-command",
    ],
)
def test_wrapper_refuses_bad_identity_and_environment(wrapper, change, message):
    run, lupin, workdir = wrapper
    result = run(change(_valid(lupin, workdir), lupin))

    assert result.returncode == 1, result.stdout
    assert message in result.stderr
    assert "--unit=" not in result.stdout  # systemd-run never ran


@pytest.mark.xfail(
    strict=True,
    reason="open decision: the wrapper accepts PATH by design; a refusal needs a pinned value",
)
def test_wrapper_refuses_path_override(wrapper):
    run, lupin, workdir = wrapper
    args = _before_separator(_valid(lupin, workdir), ["--setenv=PATH=/tmp/evil/bin"])
    result = run(args)

    assert result.returncode == 1, result.stdout
    assert "refusing setenv: PATH" in result.stderr
    assert "--unit=" not in result.stdout


def test_systemd_run_argv_from_lupin_is_accepted_by_the_wrapper(wrapper, monkeypatch):
    # The real path: loop_runtime builds the argv, the wrapper validates it.
    run, lupin, workdir = wrapper
    code = Path(workdir).parent
    monkeypatch.setattr(loop_runtime, "_caller_uid", lambda: 0)
    monkeypatch.setattr(loop_runtime, "CODE_DIR", code)
    monkeypatch.setattr(loop_runtime, "NIXOS_SUDO_WRAPPER", code / "no-sudo")
    monkeypatch.setenv("LUPIN_SYSTEMD_RUN", "/unused/lupin-systemd-run")
    monkeypatch.setenv("LUPIN_LOOP_USER", "lupin")
    monkeypatch.setenv("LUPIN_LOOP_GROUP", "lupin")
    monkeypatch.setenv("HOME", STATE_DIR)
    monkeypatch.setenv("LUPIN_EXECUTABLE", lupin)
    monkeypatch.setenv("LUPIN_HERDR_BIN", "/opt/herdr/bin/herdr")
    launched = []
    monkeypatch.setattr(
        loop_runtime, "_run", lambda argv, **kwargs: launched.append(argv) or (0, "")
    )

    loop_runtime._systemd_run("widgets", "loop", [lupin, "loop", "worker"])

    argv = launched[0]
    assert argv[:3] == ["sudo", "-n", "/unused/lupin-systemd-run"]
    assert not any("LUPIN_HERDR_BIN" in item for item in argv)  # dropped on the root path
    result = run(argv[3:])

    assert result.returncode == 0, result.stderr
    assert "--uid=lupin" in result.stdout.splitlines()
    assert "--unit=lupin-loop-" in result.stdout
