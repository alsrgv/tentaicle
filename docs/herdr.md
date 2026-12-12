# Remote terminals in Herdr

The Tentaicle plugin opens a remote terminal in a local Herdr tab or split.
The remote runs a Tentaicle agent, and the local Tentaicle client uses your
existing Google-approved login. Each enrolled agent provides one persistent
terminal with one attached client at a time.

## Set up the plugin

Use Herdr 0.9.5 or later. Run these commands from the Tentaicle checkout with a
local Herdr session running. Install `tentaicle` on your PATH and
[sign in and enroll your remote](google-auth.md) if needed.

```sh
herdr plugin link "$PWD/integrations/herdr"
herdr plugin pane open --plugin tentaicle.remote --entrypoint connect
```

Choose an online, idle machine from the list. The pane connects to that machine
using your saved registry. To open the picker in a split and use a binary from
this checkout, run the following inside the Herdr pane you want to split.

```sh
herdr plugin pane open --plugin tentaicle.remote --entrypoint connect \
  --placement split --target-pane "$HERDR_PANE_ID" --direction right \
  --env "TENTAICLE_BIN=$PWD/bin/tentaicle"
```

From inside an existing Herdr pane, you can run `tentaicle connect office-pc`
directly.

## Show a remote coding agent in the sidebar

From the checkout, pass the enrolled machine name. The launcher opens a new
tab and uses the machine name as the agent's display label in the sidebar.
When the default remote session already has a recognized agent in the
foreground, the plugin passes its type to Herdr for status detection.

```sh
./scripts/herdr-connect.sh work
./scripts/herdr-connect.sh work codex  # override detection
```

Use `claude` for an explicit Claude Code hint. With an older remote agent,
an unrecognized process, or a shell prompt, the tab opens as a normal
terminal. Detection runs when opening the tab. Reopen it to pick up a
different foreground agent. `tentaicle sessions --json work` includes an
`agent_type` for each session where Tentaicle recognizes the foreground agent.

The launcher uses the checkout's
`bin/tentaicle` when available and otherwise uses the plugin's PATH. Set
`TENTAICLE_BIN` to select a different executable.

To choose the machine interactively, open the picker with the agent type
you expect to run on the remote.

```sh
herdr plugin pane open --plugin tentaicle.remote --entrypoint connect \
  --env "TENTAICLE_BIN=$PWD/bin/tentaicle" \
  --env HERDR_AGENT=codex
```

If the remote is already attached in a plain pane, close that pane first,
then reopen it with the hint. The remote program keeps running while you
reattach.

To open a pane directly into a Codex or Claude alias, configure the remote
agent to [launch the alias through your shell](terminal-test.md#launch-an-alias-directly).

## Leave and reconnect

Close the Tentaicle pane to disconnect while leaving the remote shell running.
Open another Tentaicle pane for the same machine to resume it. If you detach
the entire Herdr client, the pane stays open in Herdr's background server and
keeps its remote connection. Running `exit` in the remote shell ends that shell.

The plugin uses local Herdr tabs and splits. Treat each enrolled agent as a
single remote terminal. Keep the remote agent running to preserve its shell.

## Expert option for fixed targets

For scripts or shortcuts that always open the same remote, pass
`--env TENTAICLE_MACHINE=office-pc` to skip the picker. This override is optional
and takes the remote's enrolled Tentaicle name.
