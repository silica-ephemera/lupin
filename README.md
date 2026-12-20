# lupin

[![CI](https://github.com/silica-ephemera/lupin/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/silica-ephemera/lupin/actions/workflows/ci.yml)

Lupin runs coding-agent loops on a group of machines (a fleet). It has 4 jobs:

1. **Routing.** It picks a model and an effort level for a task. It uses Claude,
   OpenAI, and OpenCode Go quota.
2. **Slots.** It limits how many callers use a resource at the same time.
3. **Dashboard.** A web page shows the loops. You can start and stop them there.
4. **Fleet.** It shares issue claims, quests, machine records, quota, and events
   through Redis. It ranks open issues and starts loops on workers.

> **Status:** Early software. Many defaults and data files are specific to the
> owner's fleet. Read [Known limits](#known-limits) before you install it.

![The Overview page of the Lupin dashboard. It shows 3 live loops, the next run, quota use, and recent updates.](docs/images/dashboard.png)

The Overview page of the dashboard (`lupin serve`). All names and numbers in
this picture are made up.

## How it works

Lupin does not write code. It starts coding agents. It also keeps their shared
state, so the agents do not do the same task twice.

```mermaid
flowchart LR
    trigger["Timer,<br/>dashboard button,<br/>or command"]
    redis[("Redis<br/>queue, claims,<br/>ledger, quota")]
    worker["Worker machine<br/>(lupin agent)<br/>runs a loop in<br/>a Herdr workspace"]
    github["GitHub"]
    owner(["Owner"])

    trigger -->|1| redis
    redis -->|"2, 3"| worker
    worker -->|"4, 6"| redis
    worker -->|5| github
    owner -->|7| github
```

The number on each arrow is the step number in this list:

1. A timer, a dashboard button, or a command starts a run. `lupin fleet-run`
   picks one online worker for each enabled repo. It puts a signed command in
   the Redis queue.
2. `lupin agent` on that worker reads the command.
3. `lupin agent` starts a loop in a Herdr workspace.
4. The loop claims an issue. It asks `lupin route` for a provider and an effort
   level.
5. The loop, or an agent that it starts, works in a separate Git worktree. It
   pushes a branch and opens a pull request.
6. The loop writes a handoff to the ledger.
7. The owner reviews the pull request and merges it. A loop never merges.

The dashboard (`lupin serve`) reads Redis and GitHub. It shows the loops, the
machines, and the handoffs.

## Terms

- **Loop.** A coding agent that Lupin starts for one repo. It ranks the open
  issues. It does the work, or gives it to other agents. The result is a pull
  request.
- **Claim.** A lock on one issue or pull request. It keeps two loops from doing
  the same work. It is a Redis key. It ends after 10 minutes, unless the loop
  renews it.
- **Quest.** A group of issues that one machine works on together.
- **Ledger.** A shared log of events in a repo, for example handoffs. It is in
  Redis. `lupin ledger read` shows it.
- **Tier.** A level of model choices. `lupin route` uses tier 0 for small tasks
  (`size-xs`, `size-s`) and tier 1 for all other tasks. A tier is an ordered
  list of provider and effort choices.
- **Slot.** A named limit on how many callers use a resource at the same time.
  `lupin acquire` takes a slot. `lupin release` gives it back. For example, one
  loop at a time can work on one repo.
- **Herdr.** A terminal program that runs and shows many agents at once
  ([herdr.dev](https://herdr.dev)). Each loop runs in its own Herdr workspace.
  `lupin attach` opens it.
- **omp.** The Oh My Pi coding agent
  ([source](https://github.com/can1357/oh-my-pi)). A loop can use it in place of
  Claude Code.

## Requirements

| Item | Necessary for | Notes |
| --- | --- | --- |
| Nix with flakes | All | The supported way to build Lupin. Nix supplies Python 3.15; `pyproject.toml` requires Python 3.11 or later. |
| Redis | Fleet commands, `redis` slot backend, dashboard data | Not necessary for `route` or the `local` slot backend. |
| `gh` (GitHub CLI), `git` | `gh`: claims, roadmap, dashboard. `git`: loops, roadmap. | The Nix package adds both to `PATH`. |
| systemd (Linux) | Loop workers, timers | Not available on macOS. |
| Herdr | Loop workers | The Lupin package adds it to `PATH`. Set `LUPIN_HERDR_BIN` to use another binary. |
| `omp` | OMP loops, some quota data | Not in the default package. The `with-omp` package adds it to `PATH` from a pinned input. See [Choose a package](#choose-a-package). |
| Chromium (Linux) | Screenshots in periodic debriefs | Not in the default package. The `with-chromium` package adds it to `PATH`. Without it, a debrief lists each missing screenshot and the reason. |

## Install

Run Lupin one time without installing it:
`nix run github:silica-ephemera/lupin -- --help`. To build it from a checkout,
run `nix build .`, then `./result/bin/lupin --help`.

To install it on a NixOS or nix-darwin machine, add this flake as an input. Add
`packages.<system>.default` to `environment.systemPackages`.

For the steps to set up a fleet, read [docs/install.md](docs/install.md). For
every setting, read [docs/configuration.md](docs/configuration.md).

### Choose a package

The default package is small. On its `PATH`, it has `gh`, `git`, `tmux`, and
Herdr. On Linux, it also has systemd. It has no Chromium and no `omp`.

- Chromium is a web browser. Lupin runs it without a window to take screenshots
  of the dashboard for periodic debriefs. Only Linux packages have it.
- `omp` runs OMP loops.

To add Chromium, `omp`, or both, use another package. Each line runs the
package one time:

```sh
nix run github:silica-ephemera/lupin#with-chromium -- --help
nix run github:silica-ephemera/lupin#with-omp -- --help
nix run github:silica-ephemera/lupin#with-chromium-and-omp -- --help
```

To install one of them, use its name in place of `default` in
`packages.<system>.default`. For the NixOS module, see
[NixOS module](#nixos-module).

A dry run shows what Nix would build and download. It builds nothing. This
command runs one on an empty Nix store, with only `cache.nixos.org` as the
binary cache. Replace `with-omp` with the package that you want. Add `--system
x86_64-linux` to measure that system:

```sh
nix build --dry-run --no-link --store "$(mktemp -d)" \
  --option substituters https://cache.nixos.org \
  --option trusted-public-keys cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY= \
  github:silica-ephemera/lupin#with-omp
```

The output has the lines `these N derivations will be built` and `these M
paths will be fetched (D download, U unpacked)`. A derivation is one build
step. Nix builds it on your machine, because the binary cache has no copy. The
table shows these numbers for Linux. They change when `flake.lock` changes.

| Package | System | Build steps | Download | Unpacked |
| --- | --- | --- | --- | --- |
| `default` | aarch64-linux | 42 | 360.6 MiB | 1.1 GiB |
| `default` | x86_64-linux | 42 | 369.1 MiB | 1.1 GiB |
| `with-chromium` | aarch64-linux | 42 | 800.1 MiB | 2.5 GiB |
| `with-chromium` | x86_64-linux | 42 | 819.8 MiB | 2.5 GiB |
| `with-omp` | aarch64-linux | 2004 | 993.5 MiB | 4.0 GiB |
| `with-omp` | x86_64-linux | 2002 | 1014.3 MiB | 4.0 GiB |
| `with-chromium-and-omp` | aarch64-linux | 2004 | 1.4 GiB | 5.3 GiB |
| `with-chromium-and-omp` | x86_64-linux | 2002 | 1.4 GiB | 5.3 GiB |

`cache.nixos.org` has no copy of `omp`. So Nix builds `omp` from source. This is
why the `omp` packages need about 2,000 build steps. These builds also download
source code from other servers. The Download column does not count that.

## Quick start

These commands need no Redis. Select a model for a medium-size prose task. Then
get a slot lease, check the slot, and release the lease. `lupin hold` runs a
command while you hold a lease. It releases the lease when the command stops.

```sh
$ lupin route prose size-m
claude high tier1
$ lupin acquire demo --holder me --max 1
demo:7d023867bcbed45f
$ lupin status
demo: 1/1
$ lupin release --lease demo:7d023867bcbed45f
$ lupin hold demo --holder me --wait 5 -- echo inside-lease
```

The route categories are `coding`, `general`, `frontend-ui`, `translation`,
`prose`, and `cad-spatial`. If `LUPIN_MODEL_TIERS` is not set, Lupin uses the
bundled `src/lupin/model-tiers.json` file. To use your own model tiers, set it
to a JSON file. The file must have the category that `route` selects. A category
has a `tiers` object with `tier0`, `tier1`, or both. Each
tier is a list of `{provider, effort}` choices that Lupin tries in order. Lupin
names no model. The tool that runs the work uses its own configured model. Effort
must be `low`, `medium`, `high`, or `xhigh`. If a route needs an omitted tier,
Lupin uses the next higher tier. If no higher tier exists, the route reports an
error. Lupin ignores
a top-level key that starts with `_`. The Models page shows the file path.

```json
{
  "coding": {
    "tiers": {
      "tier1": [
        {"provider": "opencode-go", "effort": "high"}
      ]
    }
  }
}
```

## Fleet setup

- **One coordinator.** A Redis server that all machines can reach. Do not bind
  it to `0.0.0.0`. Use a private network, for example a tailnet.
- **Workers.** Each worker runs `lupin agent` and runs loops in Herdr.
- **Optional: one dispatch machine.** It runs `lupin serve` and the `fleet-run`
  timer. It does not run loops.

Set the Redis connection for each machine:

| Variable | Use |
| --- | --- |
| `LUPIN_REDIS_HOST`, `LUPIN_REDIS_PORT` | Redis host name and port. |
| `LUPIN_REDIS_USERNAME` | Redis ACL user. |
| `LUPIN_REDIS_PASSWORD` | Redis password. Give it through a secret manager. Do not put it in a command line. |

Each worker needs its own key to sign remote loop commands. Lupin reads the keys
from `LUPIN_CMD_SIGNING_KEYS_DIR` or the systemd `CREDENTIALS_DIRECTORY`.

## NixOS module

`nixosModules.default` writes the service user, `lupin-agent.service`,
`lupin-serve.service`, the `lupin-quota` timer, and the `delegation-loop` timer.
Set `role` to `worker`, `dispatch`, or `both`.

```nix
services.lupin = {
  enable = true;
  role = "worker";
  redis.host = "COORDINATOR_HOST";
  redis.passwordFile = "/run/secrets/redis-password";
  signingKeysDir = "/run/secrets/lupin-keys";
};
```

The module needs these secret files:

- `redis.passwordFile`: the Redis password file. The module loads it as the
  systemd credential `redis-password`. Skip it if the coordinator has none.
- `signingKeysDir`: a directory with one command-queue key per worker. The file
  name is the worker name. On a worker, the directory must be root-owned with
  mode `0700`, and the key files must have mode `0400`. `lupin agent` gets only
  its own key (a systemd credential). The loop `systemd-run` wrapper adds
  `--property=InaccessiblePaths=<signingKeysDir>` to every unit it starts. So a
  loop unit cannot read a key or remove this property. `lupin serve` and
  `fleet-run` need the whole directory read-only. On a dispatch machine,
  `cfg.user` must be able to read it. With `role = "both"`, `serve` holds the
  directory open to `cfg.user`. A loop unit on that machine can reach the keys
  through `serve`. To keep the keys apart, use separate `worker` and `dispatch`
  machines.
- `credentialsFile`: a JSON file that maps a repository name to a GitHub token
  file, for `LUPIN_LOOP_CREDENTIALS_FILE`. The agent, dashboard, and `fleet-run`
  read it. The wrapper allows `LoadCredential=gh-token:PATH` only when `PATH` is
  a value in this file. Otherwise it rejects `gh-token`.

The default `serve.bind` is `127.0.0.1` and cannot be `0.0.0.0`. The default
`serve.port` is 8788. Without `fleetConfig`, the module writes
`/etc/lupin/fleet.json` from the `redis` options. To use one file for several
machines, set `fleetConfig` to that file.

The default `package` is the flake's `packages.<system>.default`. It has no
Chromium and no `omp`. To add them, set `package` to a package from
[Choose a package](#choose-a-package). In this line, `inputs.lupin` is this
flake, as an input of your host config:

```nix
services.lupin.package = inputs.lupin.packages.${pkgs.stdenv.hostPlatform.system}.with-omp;
```

The module also writes sudo rules for the loop user. The loop user can start and
stop `lupin-*` units and the `delegation-loop` timer. The `systemd-run` rule
names a wrapper, not `systemd-run` itself. The wrapper accepts only the options
and command that Lupin uses. So the loop user cannot pass `--uid=0` or
`--property=User=root`. `role = "dispatch"` sets `LUPIN_LOOP_COORDINATOR_ONLY`
for `lupin serve` and `fleet-run`, which hides the local loop start control.

## Dashboard

Run `lupin serve --bind 127.0.0.1 --port 8788`. Then open
`http://localhost:8788`. To see it from another computer, use an SSH tunnel:
`ssh -N -L 8788:127.0.0.1:8788 MACHINE`. The Repos and Roadmap pages read the
Git checkouts in `LUPIN_LOOP_CODE_DIR` (default `/code`).

## Commands

Run `lupin --help` for all commands. `lupin <command> --help` shows its options.

| Job | Commands |
| --- | --- |
| Suggest a provider | `route`, `classify`, `review-route`, `place` |
| Model data | `fetch-models` |
| Provider quota | `quota` |
| Slots | `acquire`, `hold`, `release`, `status` |
| Rank open issues | `roadmap` |
| Claim an issue | `claim`, `renew-claim`, `release-claim` |
| Work a set of issues on one machine | `quest` |
| Release old claims and quests | `reconcile` |
| Shared events and handoffs | `ledger` |
| Machines | `join`, `heartbeat`, `drain`, `undrain`, `machines` |
| Loops | `enable`, `disable`, `run`, `once`, `fleet-run`, `loops`, `stop`, `peek`, `attach`, `schedule`, `pause`, `resume` |
| Remote commands | `agent`, `cmd` |
| Dashboard | `serve` |

Examples:

- `lupin place 123 --explain` shows which machine should run issue 123.
- `lupin quest start --issue 123 --issue 124` claims two issues as one quest.
- `lupin ledger read OWNER/REPO` shows the latest shared events.

## Development

Enter the development shell with `nix develop`. It has Python, pytest, Redis.
Run the tests from the repo root with `pytest -q`. Before you open a pull
request, run the full gate with `nix flake check`. Some tests start a local
`redis-server`. Do not set `LUPIN_REDIS_HOST` to a shared Redis in tests.

## Contributing

Open pull requests against `main`. The owner merges approved pull requests. A
loop never merges. A reviewer who did not write the change must approve it.

By opening a pull request, you agree to license your change under the terms in
`LICENSE`.

## License

Lupin uses the Functional Source License, Version 1.1, MIT Future License
(`FSL-1.1-MIT`). The full text is in `LICENSE`.

- You may use, copy, change, and share Lupin for any purpose, except a
  competing use. A competing use is a commercial product or service that
  replaces Lupin, does the same job, or substitutes for another product or
  service we offer using Lupin.
- Running Lupin for your own work is always allowed.
- Two years after a version is released, that version also becomes available
  under the MIT license.
- If this summary and `LICENSE` differ, `LICENSE` applies.

`THIRD_PARTY_NOTICES.md` lists text from other projects. Those projects keep
their own licenses.

## Known limits


- The bundled model tiers use the owner's local `bmo` model. Set
  `LUPIN_MODEL_TIERS` to use another file.
- Only Linux is tested. The flake builds for macOS. Loop workers need systemd.

## Documentation

| File | Content |
| --- | --- |
| `AGENTS.md` | Agent and repository rules for work in this repo. |
| `docs/install.md` | The steps to set up a fleet. |
| `docs/configuration.md` | Every setting: environment variables, files, and defaults. |
| `docs/user-guide.md` | User-facing command and state behavior. |
| `docs/redis-schema.md` | Redis keys and their format. |
| `docs/delegation-loop.md` | The loop policy for this repo. |
| `skills/` | Shared skills for loops. `delegation-loop` is the main one. |
| `docs/ui-mockups.md` | Screenshots of the dashboard mockups. |
| `THIRD_PARTY_NOTICES.md` | Licenses of adapted third-party text. |
