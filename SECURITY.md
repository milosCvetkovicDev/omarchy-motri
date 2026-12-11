# Security policy

## What this plugin can do

Motri (`io.github.miloscvetkovicdev.motri`) is an Omarchy shell plugin. Like every Omarchy plugin it runs unsandboxed inside the
shell process, with your user's rights. It needs no root. The README lists what it reads, which
services it can start and stop, and how it treats untrusted text, under "Network, files and
processes" and "Security".

`omarchy plugin add` clones the default branch (`main`), and `omarchy plugin update` fast-forwards
an installed copy to the head of that branch. A change on `main` therefore reaches an installed
copy at its next update. `omarchy plugin update` shows the incoming diff and asks before it applies
it, unless you pass `--yes`: read that diff.

## Supported versions

Only the latest commit on `main` gets fixes. There are no release branches.

## Reporting a vulnerability

Please do not open a public issue for a security problem. Do not post exploit details, API keys or
journal output that holds personal data in an issue.

Report it privately instead, through GitHub's private vulnerability reporting: on the repository's
security page choose **Report a vulnerability**, or open
<https://github.com/milosCvetkovicDev/omarchy-motri/security/advisories/new>. If that form is not
available, open an issue that says only that you have a security report, with no details, and wait
for a private channel. Please include in the report:

- the commit you run (`git -C ~/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri rev-parse HEAD` when the plugin
  was installed with `omarchy plugin add`),
- your Omarchy version and the llama.cpp build,
- what you saw, and the smallest steps that reproduce it.

This is a one-person project, so there is no guaranteed response time.

Bugs, ideas and questions that are not security problems are welcome as normal issues.

## In scope

- Text from a llama.cpp server, the journal or the settings that the shell renders as markup.
- A way to make a helper script run a command it was not written to run (a program other than the
  `serverProgram` you set, or one that fails the checks the README lists under "Start and stop"),
  or send a request to a host other than loopback.
- A way to start, stop or restart a user service that the README says the plugin cannot touch.
- A way to make a helper run past the deadline and the read budget the README states, and so stall
  the shell.
- A weakness in this repository's CI or settings that lets code reach `main` without a pull request
  and a passing test run.

## Out of scope

- llama.cpp and the models themselves: report those upstream.
- Omarchy and Quickshell: report those to their projects.
- An attacker who already runs code as your user.
