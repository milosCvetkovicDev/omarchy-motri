<p align="center">
  <img src="assets/logo.svg" width="140" alt="A llama looks out of a status bar; its neck is a level meter">
</p>

<h1 align="center">Motri</h1>

<p align="center">
  <a href="https://github.com/ggml-org/llama.cpp">llama.cpp</a>, watched from the Omarchy bar: see what your local llama.cpp servers are doing,<br>
  the loaded model, live tokens per second, and a panel to load, unload, start and stop them.
</p>

llama.cpp's `llama-server`, watched from the bar: Motri (`io.github.miloscvetkovicdev.motri`) is an
Omarchy shell plugin, a bar widget and a panel for `llama-server` on `127.0.0.1`, in single-model
and router mode. It asks loopback ports only, sends no API key and
needs no root.

- **In the bar:** the generating model and its tokens/s, or what is loading, or the loaded model's
  name; the other states are under [What it shows](#what-it-shows).
- **In the panel:** every server with its models, context size, slots and speeds; `load` and
  `unload` for a router; start, stop, restart and logs; copy-ready endpoint snippets; the first
  NVIDIA GPU.
- **A swap guard** for a GPU that holds one model at a time: loading a second model becomes an
  explicit switch. See [Swap guard](#swap-guard).
- **A request history** read from the journal. See
  [Request history](#request-history-binllama-reportsh).

The default port is 9931, the default of current `llama-server` builds (older builds used 8080;
add it to `ports` if your server listens there), and the widget reads whichever
`llama-server` answers there, single-model or router. Port 9931 is mapped to the user unit
`llama.service`. A port you add without a unit is started through a transient unit that runs the
program you name in `serverProgram`; with none set, such a port offers no start. See
[Start and stop](#start-and-stop). [Settings](#settings) changes the ports, the unit mapping and the
program.

## Requirements

- Omarchy with shell plugins (the `omarchy plugin` commands).
- A llama.cpp `llama-server` on a loopback port. `--metrics` adds the speeds and token totals;
  without `/slots` the bar cannot show live tokens/s.
- At these paths: `/usr/bin/bash`, `curl`, `jq`, `ss`, `systemctl`, `systemd-run`, `journalctl`,
  `timeout`, `head`, `cat`, `grep`, `realpath` and `stat` (all under `/usr/bin`).
- Optional, also under `/usr/bin`: `nvidia-smi` for the GPU row, `wl-copy` for the copy buttons, `xdg-open` for the web
  UI, `notify-send`, and a terminal for the logs. The helpers run with `PATH=/usr/bin`, so the
  terminal itself must be under `/usr/bin` too: `xdg-terminal-exec` is used when it finds a
  terminal there, else the first of `ghostty`, `alacritty`, `kitty` and `foot`; with none of them
  a notification says so. An `xdg-terminal-exec` whose own file does not name `--print-id` (one
  too old to know it, or a wrapper script that only passes its arguments on) is never asked first:
  it comes after those four, and when it finds no terminal either, no notification is sent. If
  the launcher behind your wrapper knows the option, name `--print-id` in the wrapper to have it
  asked first; a comment is enough.

## Install

```sh
omarchy plugin add https://github.com/milosCvetkovicDev/omarchy-motri.git --enable
```

Omarchy clones the repository into `~/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri`.
`--enable` asks which bar section the widget goes to (it preselects `right`). Without `--enable`,
`omarchy plugin add` asks whether to enable the plugin; if you say no, turn it on later with
`omarchy plugin enable io.github.miloscvetkovicdev.motri`.

A plugin runs unsandboxed inside the shell, so read the code before you enable one.
[SECURITY.md](SECURITY.md) says what this one can do and how to report a problem.

## Update

Coming from 2.x (`milos.llama`)? Follow [From 2.x](#from-2x-milosllama) first; an update in place
does not move it.

```sh
omarchy plugin update io.github.miloscvetkovicdev.motri
```

It shows the incoming diff and asks before it applies it.

### From 2.x (`milos.llama`)

3.0.0 renames the plugin to Motri. The id changes from `milos.llama` to
`io.github.miloscvetkovicdev.motri`, and the widget's transient unit from
`milos-llama-server-<port>` to `motri-llama-server-<port>`. Omarchy names a plugin's folder after
its id when it adds the plugin, and the bar entry names the id too, so do not update a 2.x copy in
place: `omarchy plugin update` would leave a folder named `milos.llama` holding the new id, and the
bar entry pointing at the old one. Without an id it updates every plugin, showing each diff and
asking first unless you pass `--yes`; answer no for `milos.llama`, and move it by hand instead with
the steps below. If the update already went through, the same steps fix it; run all four, in order:

1. While the old widget is still on the bar, note its section and settings. This prints its bar
   entry; a key that is missing has no value set (the default):

   ```sh
   jq -c '.bar.layout | to_entries[] | .key as $s | .value[]
     | if type == "string" then {id: .} else . end
     | select(.id == "milos.llama") | {section: $s} + .' ~/.config/omarchy/shell.json
   ```

2. Stop every server the old widget started. 3.0.0 looks for the new unit name only, so it would
   show such a server as started outside the widget and could not stop it:

   ```sh
   systemctl --user list-units 'milos-llama-server-*'
   systemctl --user stop milos-llama-server-<port>
   systemctl --user reset-failed 'milos-llama-server-*'   # clears units that had already failed
   ```

3. Take the old widget off the bar and remove the plugin. `disable` drops its bar entry together
   with its settings:

   ```sh
   omarchy plugin disable milos.llama
   omarchy plugin remove milos.llama
   ```

4. Add it again with `--enable`, as under [Install](#install), and pick the section you noted
   (`omarchy bar move` places it more exactly; `omarchy bar set` needs the widget on the bar).
   Then set each value you noted, for example:

   ```sh
   omarchy bar set io.github.miloscvetkovicdev.motri ports '9931,9932'
   omarchy bar set io.github.miloscvetkovicdev.motri serverProgram '~/.local/bin/llama-start'
   omarchy bar set io.github.miloscvetkovicdev.motri pollSeconds 3 --json
   ```

   `units` is set the same way as `ports`.

`bin/llama-report.sh` still accepts `milos-llama-server-<port>`, so the request history of a
server that 2.x started stays readable. Name that unit, as the default units do not include it:

```sh
bash ~/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri/bin/llama-report.sh 7d text milos-llama-server-<port>,llama
```

### From a version without `serverProgram`

The default `ports` was `8080,9931`, and a port without a unit started the fixed
`~/.local/bin/qwen4-server`. If you relied on either, set them after the move above:

```sh
omarchy bar set io.github.miloscvetkovicdev.motri ports '8080,9931'
omarchy bar set io.github.miloscvetkovicdev.motri serverProgram '~/.local/bin/qwen4-server'
```

A server the old version started on a port you no longer watch keeps running, out of the swap
guard's sight; stop it with `systemctl --user stop milos-llama-server-<port>`.

## What it shows

Bar: a brain icon plus, by priority:

- a generating model's short name and live tokens/s (`<name> gen` while the rate is not known);
- `switch failed` (in the urgent color) or `switching`;
- a model's short name with `prompt` (it reads the prompt), `loading` or `starting`;
- the short name of the model in GPU memory (`ready` if it has none), plus `+1` in the urgent
  color when two models hold GPU memory at once;
- `failed` when a single-model server's unit failed;
- `?` when the helper fails, a port answers but not as a llama-server, or any port's state is not
  known (the cases are listed under [Swap guard](#swap-guard));
- otherwise nothing but the icon: no model is in memory.

A short name is the part of the model name after the last `/`, at most 16 characters.
Left click opens the panel, middle click opens the first ready server's web UI, right click
refreshes. The tooltip has one line per server.

Panel, one block per server:

- state, build, the systemd unit and whether the listening process runs in it;
- for a router: up to 16 of its models (those that hold the GPU first) with their status, `load`
  and `unload` (the chip reads `load · replaces qwen4` while another model holds the GPU; a
  sleeping model offers both);
- for each loaded model: alias and file, context size, slots, reasoning levels, inputs, average
  prompt and generation speed, token totals, running and waiting requests, peak context use
  (needs `llama-server --metrics`; a server started with `--api-key` answers 401 to the data
  endpoints, and the panel says so, because the widget sends no key);
- start, stop, restart, logs, web UI.

Below the servers: the endpoint of the selected model (`use` picks one) with copy buttons for the
URL, an OpenAI env block, an Anthropic-compatible env block, a `curl` example and a TypeScript
(`openai` SDK) example; the first NVIDIA GPU (VRAM, utilisation, temperature, power), read only
while the panel is open, so it appears with the first poll after the panel opens.

Live tokens/s comes from `/slots`. Without it (`--no-slots`, an API key, or an answer over
1 MiB) the bar shows `<name> gen` while the metrics count a running request and the name alone
otherwise; the panel says `generating` or `ready`, never `idle`.

## Settings

Per widget in `~/.config/omarchy/shell.json`:

| Key | Default | Meaning |
|---|---|---|
| `ports` | `9931` | llama-server ports on 127.0.0.1: comma-separated integers 1-65535, at most 4, duplicates dropped; anything else is refused as a whole and the bar shows `?` |
| `units` | `9931=llama` | `port=unit` pairs for servers that have their own systemd user unit file; a port not listed uses the widget's transient unit `motri-llama-server-<port>`. A mapped unit name must start with `llama` and match `^llama[A-Za-z0-9_-]{0,59}$` (at most 64 characters, no dots, no `@`, `.service` is added), so a typo cannot point start, stop or restart at an unrelated service such as `pipewire`; anything else is refused as a whole |
| `serverProgram` | empty | the one program that start runs for every port without a `units` entry (see [Start and stop](#start-and-stop)); empty: such a port shows no start or restart, and the panel says so. An absolute or `~/` path from `A-Z a-z 0-9 . _ / + -`, no empty, `.` or `..` segment, at most 256 characters, no arguments; anything else is refused and the bar shows `?` |
| `pollSeconds` | `3` | bar refresh interval, 2-60 s (1.5 s while a request runs or a switch waits, 2 s while the panel is open, at least 10 s while nothing listens) |

## Router mode

A llama-server started without a model is a router: `/props` says `"role": "router"`, `GET /models`
lists the models it can load, and `POST /models/load` / `/models/unload` load and unload one.
A GET with `?model=<id>` makes the router load that model unless `autoload=false` is set.

The widget therefore asks a router only for `/health`, `/props` and `/models`, and then, for each
model the router reports as `loaded` (at most 4), `/slots`, `/metrics` and, while the panel is
open, `/props`, each with `?model=<id>&autoload=false`. A model that is not loaded (unloaded,
sleeping, loading, downloading, or a status the widget does not know) is never asked about, so
polling never loads or wakes a model. Loads and unloads happen only on a click.

The model list counts as known only when `GET /models` answered 200 with a `data` array
(`modelsState` `ok`). `modelsTotal` is the number of entries the router reported, before the cap
of 16 and before entries with an id outside the identifier rule are dropped, so a list the widget
shows only in part is visible as `modelsTotal` larger than the list. Within the cap, models that
hold the GPU (loaded, loading, sleeping) or have an unknown status are listed first, the others
fill the rest, and the list keeps the router's order. `modelsOmitted` counts the entries left out
(`count`) and how many of them hold the GPU (`holding`) or have an unknown status (`unknown`). A
status outside the known set (`unloaded`, `loading`, `loaded`, `sleeping`, `downloading`,
`incomplete`) is kept as `unknown`, never dropped.

Sleeping (`--sleep-idle-seconds`): `/health`, `/props`, `/models` and `/metrics` do not wake a
sleeping server, `/slots` does. A single-model server whose `/props` says it sleeps is therefore
not asked for `/slots` in that poll. A server whose `/props` does not answer 200 with a JSON object
has an unknown role (`role: null`, with `propsState` saying why): the helper then asks it for
nothing else, because a router answers 400 to `/slots` and `/metrics` without a model.

## Swap guard

The GPU holds one model at a time. A model holds it when a single-model server is starting,
loading or ready, or a router model is loaded, loading or sleeping (a sleeping model reloads on
its next request, so a switch unloads it too).
Loading or starting B while A holds it becomes an explicit switch (the chip says
`load · replaces A` or `start · replaces A`):

1. unload A (router) or stop A's unit (single-model server);
2. wait until a poll shows A gone, at most 90 s; otherwise the switch stops with a visible
   `switch failed`, and the panel lists the commands that already ran;
3. plan again on that poll: if another model took the GPU meanwhile, or a port's state is not
   known, the switch fails here and B is not started or loaded;
4. load or start B.

Each command also has 90 s to report back (the widget kills it after 85 s); a failed switch stays
on the bar until it is dismissed in the panel.

The guard fails closed. While any configured port's state is not fully known, every start and
load is refused with a message: a port that timed out, was not asked (`skipped`, the helper's
time budget ran out), answered with an error or not as llama-server, answered without saying
whether it is a router, a router whose model list did not answer, does not add up (listed plus
left out is not the router's count), has a model in an unknown status, or left out a model that
holds the GPU, a router still starting, a service port not seen this session that is
starting, or a stopped server whose unit state could not be read or is still stopping. Such a port is shown as unknown, never as busy or as a second model.
The same holds for a server the widget started (`motri-llama-server-<port>`, or a 2.x
`milos-llama-server-<port>`) on a port that is not in `ports`, or on a port in `ports` under the
name the widget does not read for that port (a switch cannot stop that one): it may hold the GPU
where the widget cannot see it, so the message names it and how to stop it. Starts, loads and the restarts
above are also refused while those units cannot be listed.
A click is also refused, and a fresh poll started, when the last status is older than two poll
intervals, or was read with other `ports` or `units` than the settings have now.

A switch lives only in the running widget. A plugin reload or shell restart in the middle of one
drops it: a model already stopped or unloaded stays that way, the target is not started or
loaded, and the panel does not remember or mention it afterwards. Check the panel and start the
target by hand.

It runs only on a click, one action at a time; a second click while one runs is ignored. A click
on a model's row runs nothing when a poll put another model in that row, or changed the number of
rows, between the press and the release, and the panel says so. A holder
the widget cannot stop (a server started outside any known unit) blocks the switch with a message
instead of being worked around. Starting a router is planned like any start, because its preset
can load a model on startup (`load-on-startup`), which the widget cannot see in advance. For the
same reason, restarting a router is refused, with a message, while a model on another port holds
the GPU or another port's state is not known, or while the last status is not fresh; its own
models do not count, since they stop with it. The same rule holds for a server on the widget's
transient unit: its restart runs the current `serverProgram`, which may not be the program that
started it. Restarting a single server on a mapped unit keeps its own model. The role
of a port is known when it answers ready with a role now, when it is on the widget's transient
unit (taken as a single-model server until it answers with its own role; a start releases the GPU
first whichever role the started server has, and restart is offered only to a server that answers,
so a `serverProgram` that starts a router is planned safely too), or when a port mapped to a service unit in `units` answered with a role earlier in this
session (the role seen last wins; ports no longer configured are forgotten). A service port that
has not answered in this session has a guessed role: it is shown as a router, but no plan rests
on the guess. Starting it is a plain start while nothing holds the GPU, and is refused while
anything holds it; while its unit runs (active, activating, reloading) but the port does not
answer yet, it counts as unknown and every start or load is refused until it answers. In
practice: after a shell restart, a stopped router can be started from the widget only while
nothing is loaded, until it has answered once. The start and load chips take their label
(the plain verb, or the verb plus what it replaces) from the same plan the click runs.

The panel's delegates read each server and model from the validated status object by index, never
from a Repeater's `modelData`: that is a copy in which a nested array is no longer a JavaScript
array, so a complete model list would be read as "did not answer".

## Start and stop

For a port with a `units` entry, start, stop, restart and logs use that unit
(`systemctl --user start llama.service`, `journalctl --user -u llama.service`).

Other ports use a transient unit: `start` runs the program named in `serverProgram` as
`motri-llama-server-<port>` (`systemd-run --user`, `Type=exec`), with the port in
`LLAMA_ARG_PORT`, llama-server's own environment variable for `--port`. One program serves every
such port. It is empty by default, and then such a port shows no start or restart, only a note in
the panel. Set it, for example, to a script of your own:

```sh
omarchy bar set io.github.miloscvetkovicdev.motri serverProgram '~/.local/bin/llama-start'
```

Before a start, and before a restart stops anything, the control helper checks the program and
refuses it with a notification unless all of these hold: the value is an absolute or `~/` path
from `A-Z a-z 0-9 . _ / + -`, with no empty, `.` or `..` segment, at most 256 characters and no
arguments (the widget checks this too, and the bar shows `?` for a value that breaks it); the path,
with every symlink resolved, still uses only those characters and is at most 512 long; it is a
regular executable file; and
the file and every folder above it are owned by you or root and not writable by group or others. So
a program below `/tmp` is refused, and so is one in a folder another user can write. systemd-run
gets the resolved path as an argument, never through a shell. Since only you or root can change
anything on that path, the time between the check and the start gives no one else a way in.

The widget checks only the value's form. In a switch, where the start is the last step, it first
runs the file checks alone (`llama-ctl.sh check <port> <program>`, which touches no unit), so a
program that fails them (missing, not executable, in a folder others can write) fails the switch
before the other model is stopped or unloaded. After the check, the switch is planned again on the
next poll, and it fails with nothing released unless that plan gives the same steps, whatever the
order of the releases (a port whose state that poll cannot read fails it too; click again). The
start checks the file again.

systemd owns the process tree, so stop reaches every child, there are no PID files, and the log is
in the user journal:

```sh
journalctl --user -u motri-llama-server-9932 -f
systemctl --user stop motri-llama-server-9932
```

A server that cannot be executed fails the start with a notification; one that exits with an
error later (a missing model, out of GPU memory) shows as `failed` until the next start. A stop
you ask for is never reported as a failure once systemd ran it. Stop and start first read the
unit's state: when it cannot be read (no answer from the user manager within 3 s, or no state
at all) the action fails with "Could not read the state of <unit>." instead of doing nothing and
reporting success; only an `inactive` (or `failed`, which is reset) unit makes stop a no-op. A
start on a unit that systemd is about to restart after a failure (`activating`, sub-state
`auto-restart`) fails with a notification that points at its log; a unit that is already starting
counts as started.

The program must take its port from `LLAMA_ARG_PORT` (or not set `--port` at all) and should
bind 127.0.0.1. A server started any other way is shown, and the panel says which unit its
listening process runs in (from `/proc/<pid>/cgroup`), but the widget only stops units it knows.
For a `llama*` unit the panel's note gives the `units` entry that maps it; for a 2.x
`milos-llama-server-<port>` unit, which `units` does not accept, it gives the stop command.

## Request history (`bin/llama-report.sh`)

The bar shows the present; `/metrics` holds only averages and restarts from zero with every
process. The per-request history is in the systemd user journal, where llama-server logs the prompt
time, the generation time, the token counts and `truncated` for every finished request. The report
reads those lines (read-only, nothing is sent to a server and nothing is written):

```bash
bash ~/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri/bin/llama-report.sh today
bash ~/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri/bin/llama-report.sh 7d
bash ~/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri/bin/llama-report.sh 24h json
bash ~/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri/bin/llama-report.sh 7d text motri-llama-server-9932,llama
```

Without units it reads `llama`, the unit of the default `units` setting. A journal read that
fails prints an error (`journal read failed` or `journal read timed out`), not an empty report.
One case is not told apart: a `--grep` read that prints nothing and exits 1 for another reason
(such as a journalctl without pattern support), while the same read without `--grep` works,
looks like a search that matched nothing.

One row per local day, unit and model: finished requests, generation tokens/s (median and the
slowest 5 %, over requests that generated at least 10 tokens), prompt tokens/s (prompts of at
least 100 new tokens), new prompt tokens per request (median and largest), the largest context in
use, how many requests were truncated, and request duration (median and p95). Below the table:
requests still open, `Failed with result` lines from systemd, and warning and error lines counted
by level, tag and function (the message text is never copied).

Limits: the rates are the ones the server printed; a router model is named by the router's
`spawning server instance with name=` line and a single server by its model file, so a model that
started before the period shows as `unknown`; a request that never reached its release line has no
row; the history goes back as far as the journal does. The widget does not run this script.

## Network, files and processes

- Network: only `http://127.0.0.1:<port>` for the configured ports: `GET` `/health`, `/props`,
  `/metrics`, `/slots`, `/models` as above, and `POST /models/load` / `/models/unload` with a
  `{"model": "<id>"}` body on a click. Nothing leaves the machine. Loopback is not authentication:
  when a server is down, any local program can take its port, and the web UI button and the copied
  snippets would then point at it (its answers are still validated like any other). The `ports`
  setting can name any loopback port, so the fixed GETs above can reach any local service; they
  carry no body and follow no redirect, and only a 200 `{"status":"ok"}` on `/health` leads to the
  others. A local service with a state-changing GET on those paths would be affected (none is
  known).
- Files written: none by the widget, which keeps its state in memory. While a started server runs,
  systemd keeps the transient unit file in `$XDG_RUNTIME_DIR/systemd/transient/`.
- Processes: `bin/llama-info.sh` per poll (`curl`, `jq`, one `systemctl --user show`, one
  `ss -Hltnp`, and `nvidia-smi` only while the panel is open); `wl-copy` for the copy buttons;
  `xdg-open` for the web UI; for logs, a terminal running `journalctl`, after `grep` has looked
  for `--print-id` in `xdg-terminal-exec` and, when it is there, `xdg-terminal-exec --print-id`
  has said whether it finds a terminal; `realpath` and `stat` to check `serverProgram`, then
  `systemd-run` and `systemctl --user` for start, stop and restart; `jq` and `curl` for load and
  unload; `notify-send` when an action fails; and the `serverProgram` you set, which systemd runs
  in the transient unit. The helpers also use `timeout` to end a call that takes too long and
  `head` to cap what they read.

## Security

Written to the Omarchy plugin marketplace rules (`SECURITY.md` of
`omacom/omarchy-plugin-marketplace`, and the reviewers' checklist in
`wbso-ai/omarchy-plugin-security-skill`):

- every QML `Text` sets `textFormat: Text.PlainText`; strings for the host-rendered button text
  and tooltip go through `Model.plain()` (no `<`, `>`, `&`, control or bidi characters, capped);
- colors are theme roles (`Commons.Color`), no fixed hex values;
- no `StdioCollector`: helper output is read in raw chunks with a budget of 256 Ki characters, and
  overflow kills the helper and discards the data; an outer 25 s deadline (then SIGKILL 2 s later)
  ends a stuck helper;
- the helper caps every response at the producer (`curl --max-filesize` plus `head -c`; overflow
  is a failure, with or without a Content-Length header), reads HTTP status codes instead of
  folding them, shares one 10 s budget across all HTTP calls of a poll, started after the one
  `systemctl` and the one `ss` call (3 s each at most) and timed on the monotonic `/proc/uptime`
  clock (worst case about 21 s with `nvidia-smi`'s 4 s; a port not asked because the budget ran
  out is reported as `skipped`, not as a timeout), uses absolute tool paths and a fixed `PATH`, ignores proxies,
  allows `http` to loopback only, and re-shapes every value into a closed schema with jq (finite
  numbers in range, short strings, allowlisted identifiers; model ids match
  `^[A-Za-z0-9][A-Za-z0-9._:/+-]{0,127}$` and are URL-encoded in queries);
- `ports` and `units` are validated in QML and again in both helpers (a mapped unit name must
  start with `llama`, `^llama[A-Za-z0-9_-]{0,59}$`, so the widget cannot start, stop or restart
  any other user service); model ids in QML and in the control helper, which builds the JSON body
  with `jq --arg`; both helpers refuse extra arguments;
- `serverProgram` is validated in QML and again in the control helper, which then resolves it and
  checks the file and every folder above it (owned by you or root, not writable by group or
  others) before it reads a unit's state or stops anything; systemd-run runs the resolved path
  (see [Start and stop](#start-and-stop)). The widget never runs a program for a port with no
  `serverProgram` and no unit;
- every command is an argv array; no shell strings, no `eval`, no values in arithmetic before
  validation; `--` before data for `wl-copy`, `systemctl` and `curl`;
- the status poll and every control action (start, stop, restart, load, unload) run their helper
  from a cleared environment that keeps only `HOME`, `USER`, `LOGNAME`, `LANG`, `PATH`,
  `XDG_RUNTIME_DIR`, `DBUS_SESSION_BUS_ADDRESS`, `WAYLAND_DISPLAY`, `DISPLAY` and
  `XDG_CURRENT_DESKTOP` (what `systemctl --user` and `notify-send` need), so `BASH_ENV`, `ENV`
  or `LD_PRELOAD` from the shell's environment never reach bash. The exception is the logs
  action: it runs `llama-ctl.sh logs` through `Quickshell.execDetached` and inherits the shell's
  full environment, because it opens a terminal;
- no privilege, no `sudo`, no edits to `shell.json` or Hyprland config, no IPC handler.

Known limit: a helper killed at its deadline leaves its own children (curl, jq, nvidia-smi) to
finish on their own deadlines, at most about 4 s.

## Tests

Offline and dependency-free beyond the tools the widget uses:

```sh
bash ~/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri/tests/run-tests.sh
```

A fake llama-server (`tests/fake-llama.py`) sends markup, wrong types, out-of-range numbers,
oversized bodies with and without Content-Length, 401, 501, a non-llama 404, a `/props` that
fails (500, not JSON, over 2 MiB), a sleeping server, slow answers, and router scenarios (a dozen
models in every status, unknown and missing statuses, a list of 20, a model list that fails or
is too large, an API key, refused loads, per-model answers slow enough to use up the time budget).
It creates its request log before it reports its port and records every request; the suite
asserts that each per-model GET carries `autoload=false`, that no model that is not loaded is
asked about, that a sleeping server gets no `/slots`, that a port whose role is unknown gets
nothing else, that a skipped port gets no request at all, and that load and unload send the
expected body. A missing log fails every count, so a count of 0 cannot pass when the fake never
started. Control tests run against the fake only, in an empty environment without a session bus;
there, stop, start and restart must fail because the unit state cannot be read. The
`serverProgram` checks are tested there as well: each refused value or file (missing, a folder,
not executable, writable by the group, below `/tmp`, a symlink to a path with other characters,
none set) must fail before the state read, also on restart, and `/usr/bin/true` and a symlink to it
must pass them. A file owned by another user is not tested, since that needs a second account.
`Model.js` (validation, state, swap guard and its wiring: plan, step exits, the re-plan before the
last step, timeouts, failure text; bar text) runs under `qmltestrunner`, and so does
`LlamaChip.qml` with real mouse events (`tests/stubs` stands in for the shell's `qs.Commons`). The
longest restart is traced, and the time limits of its commands must add up to less than the 85 s
at which the widget kills it. The QML audit is
first checked against fixtures it must flag. Full mode also reads the real `nvidia-smi`, systemd
unit state and listening sockets, read-only.

`tests/look.sh` renders the bar in each demo state (`off`, `qwen4-idle`, `qwen4-generating`,
`inkling-loading`, `inkling-idle`, `switching`, `two-models`, `helper-error`, `unknown-port`,
`plan-blocked`, `switch-failed`; the tool renders the bar only, not the panel) to
`/tmp/llama-v2-look/<state>.png` with `omarchy agent look plugin <dir> --set demo=<state>`; a demo
widget starts no process and ignores clicks. Setting `demo` back to an empty string drops the
fixture and polls again.

## Removing

```sh
systemctl --user stop motri-llama-server-<port>   # for each port where the widget started a server
omarchy plugin remove io.github.miloscvetkovicdev.motri
```

`omarchy plugin remove` deletes the plugin folder when it is a git checkout, which is what
`omarchy plugin add` makes. A linked folder is only unlinked. A folder without a `.git` directory
(a hand-made copy) is moved to `~/.config/omarchy/plugins/.io.github.miloscvetkovicdev.motri.bak.<UTC timestamp>`
instead; delete that backup yourself when you no longer need it. Nothing else stays behind: systemd unloads the transient unit when it stops (a
failed one stays listed until `systemctl --user reset-failed motri-llama-server-<port>`); its log
lines stay in the user journal until journald rotates them.

## Issues and security

Bugs, ideas and questions are welcome as issues. For a vulnerability, follow
[SECURITY.md](SECURITY.md) and keep the details out of public issues.

## License

MIT. See [LICENSE](LICENSE).
