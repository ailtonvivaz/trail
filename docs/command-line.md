# Command line guide

## Choosing the device

If only one device is in use, Trail remembers it for this session until the daemon restarts.
Running simulators and emulators count as devices in use. To keep a physical device in use, run
`trail devices use <device>`. To target an idle phone for one command, pass `--device <device>`.

If you have one device in use per platform, set `export TRAIL_DEVICE=ios` in one shell and
`export TRAIL_DEVICE=android` in another. For automation, use canonical IDs from `trail devices list`.
If the default goes offline, reconnect it or choose another device explicitly.

A launcher that starts a fresh CLI process for each step can pass the same `TRAIL_SESSION_ID` to every step
of one task (1–64 ASCII letters, digits, dots, underscores or hyphens). Use a different ID for each task.
Each MCP server has its own session. Start it with `TRAIL_DEVICE` or pass `deviceId` per call.

## Choosing the app

`trail app select com.example.app` selects an app without opening it. Launch and activate also select it. A launch from the CLI or MCP selects the app in Trail Desktop too; select and activate do not.
`snapshot` follows focus. Element actions, scrolling and waits expect the selected app in focus, or use the
focused app if none is selected. After switching apps, read the screen and use `--app` for one step or
select the new app. Use `trail app context` to check both focus and selection.

## Agent skills

The [product skills](../skills/) each include a `SKILL.md` and a `references/` folder.
The installer adds `trail` for everyday navigation and six skills you can use independently.
Choose `trail-testing` for interactive regression checks, `trail-scenarios` for Scenario files,
`trail-accessibility` for screen reader journeys, `trail-debugging` for logs and network failures,
`trail-evidence` for screenshots and video, or `trail-simulation` for device conditions.
Read the same guides with `trail guide` or open `skill://trail/SKILL.md` in an MCP client.

Run `trail integrations status` to check the installation. Repeat `install-skill` to update the set.
For example, `trail integrations install-skill codex --remove` removes the set from Codex.
The Trail skills belong to Trail: `install-skill` and Trail Desktop replace them with this version, edits
included, and Trail Desktop updates them by itself for an agent connected to it. To add your own, make a skill
beside them. A folder or link Trail didn’t create at one of their names is never touched; `--force` deletes it
and installs, with no backup. Installing skills leaves MCP toolsets unchanged.
