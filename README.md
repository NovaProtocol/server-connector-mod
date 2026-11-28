# server-connector-mod

Routing for a Factorio world split across several servers, one per planet plus one
for the space platforms. This mod runs inside **one** of those servers.

A mod cannot see past its own save, so everything outside this server belongs to the
manager: where each player's body is, and what the other servers are. The mod is an
interface to Lua and holds no policy of its own — what it does is report what only it
can see, and execute what the manager asks.

## Solo mode

The manager withholds the fleet topology from a **Single Server** profile. An identified
server with no topology is therefore solo: the connector still reports UPS, RAM, players
and speed over UDP, and still accepts `set_speed` / `set_paused`, but it creates no
planet connectors, server selector, custom surfaces or fleet research. A multi-server
profile receives `set_topology` and behaves exactly as before. This keeps one copy of the
mod for both kinds of profile while leaving a solo world an ordinary Factorio game.

## Getting the manager's calls in

Two channels, both over the generic `udp-net` library:

| Call | Carries |
|---|---|
| `set_instance(id)` | Which planet (or `space`) this server handles |
| `set_topology(servers)` | Every server's id, name and client address |

The mod calls `helpers.recv_udp()` every tick through `udp-net`; the manager's calls are
`udp-net` request/reply datagrams to this instance's Lua UDP port. The old
`server-connector-call` console command and remote interface are gone. A single narrow
`server-connector-bootstrap pause|unpause` command remains for a save that opens
tick-paused, where UDP cannot be read; it carries no data.

**Identity is pushed, not configured.** The intended carrier was the startup setting
`server-connector-instance`, but a headless server does not import
`mod-settings.json` — it compiles `mod-settings.dat` from defaults and ignores the
JSON beside it, so the setting never arrives, whether the file sits in `config/` or
next to `mod-list.json`. The node pushes the id instead, and the setting stays as the
fallback for anyone who sets it by hand in the game.

Until `set_instance` lands the mod is `unconfigured` and routes nobody. That is the
safe direction: a wrong instance would send players to the wrong server.

## The call surface

One UDP RPC surface, `{"fn": "...", "args": [...]}`, answering with JSON. One name that
does not move as the interface grows.

**Nothing here is a script command, so using it never stops achievements.** `/c` and
`/sc` are script commands: they permanently mark the save as cheated and they echo
into the chat. The manager talks to this mod through `udp-net` instead.

| `fn` | Does |
|---|---|
| `set_instance(id)` | Sets this server's identity. Returns `unchanged` for the id it already holds, and `skipped` while anybody is connected. |
| `set_topology(servers)` | Replaces the destination set, including each entry's optional `online`, `players` and `note`. Returns `unchanged` for the same set, and `skipped` while anybody is connected. |
| `set_server_status(id, online, players)` | Updates only those live fields on one existing entry, then refreshes open server windows. Unknown ids return `false`. |
| `set_body_location(name, id)` | Tells this server where a player's body is. `nil` or this instance means "here". Reports `destroyed_character` when it removed one here. |
| `research_state({offset, limit})` | One page of this server's researched technologies, with the total. |
| `research_levels({offset, limit})` | One page of this server's level-based technologies: each technology's level, and whether this server can take a write for it. An infinite research is advanced rather than finished, so it is never in `research_state` and its level is only here. |
| `apply_research({researched})`, `{levels}` or `{current, progress}` | Marks technologies done, raises technology levels, and sets where the shared research stands. A level is raised and never lowered, and one this server has not unlocked is skipped rather than forced open. |
| `drain_events()` | Everything the game has told this mod since the last drain. |
| `set_paused(paused)` | Holds the game still, or lets it run. |
| `set_speed(speed)` | Sets the world's speed, and keeps it for a restart. |
| `create_surfaces(entries?)` | Makes this instance's surfaces. With a list, it creates the custom surfaces the manager declared, including their seed, cliffs and water. `skipped` while anybody is connected. |
| `research_all()` | Unlocks every technology on this force. For a custom instance in `all` mode. |
| `delete_surface(name)` | Removes one custom surface. Refuses the primary and anybody connected. |
| `sweep_foreign()` | One pass over the chunks on surfaces this instance does not own. Returns how many it removed. |
| `request_platform({planet, name, starter_pack, quality})` | Recreate a pending platform request on the planet's own server. Idempotent by name. |
| `request_moved_ack({id})` | Mark a moved request acknowledged, so the origin stops re-sending it. |
| `request_purge_mode({live})` | Arm or disarm the wrong-planet request purge. Dry-run unless armed. |
| `request_probe()` | Every platform with its pending verdict, planet and starter pack. |
| `surfaces()` | What surfaces this world has, and which of them are platforms. |
| `settle()` | Brings the world into line: crash site, surfaces, spawn point. Nobody connected only. |
| `mirror_platforms(entries)` | Makes, keeps or removes this server's copies of the fleet's platforms: hub, matching cargo bays, no asteroids. Called over RCON, nobody connected only. |
| `platforms()` | What this server's platforms are. Read-only. |
| `platform_meta()` | Cheap platform metadata: index, name, state, position fields, cargo-bay count from the surface and the request hash. No inventory. |
| `platform_hub_dump({index, cursor, limit})` | One page of a hub's cargo and requests, with `next`, `total`, `hash` and `done`. |
| `platform_cargo(index)` / `platform_requests(index)` | The unpaged hub read, for a manual call. |
| `platform_audit()` | Raw item totals summed across every platform on this server. |
| `apply_cargo_delta({platform, ordinal, ops})` | Applies a manager-computed cargo difference; positive inserts, negative removes. `ordinal` selects among platforms that share a name. |
| `apply_requests({platform, ordinal, requests})` | Replaces a copy's requests, selected the same way; refused while anybody is connected. |
| `platform_api()` | Which platform calls and names this build actually has. Read-only. |
| `surface_api()` | Which surface calls this build actually has. |
| `report()` | Instance, tick, bodies, speed, connected players, destinations, surfaces and unlocked planets. |

Three of these are orders that change the world. `set_instance`, `set_topology` and
`create_surfaces` answer `{skipped = "somebody is connected"}` and write nothing while a
player is connected: an RCON-driven change is not replicated to a client, so the next crc
comparison desyncs it. `set_instance` and `set_topology` also answer `{unchanged = true}`
when they are told what they already hold, which is what makes a retried push harmless. The
node retries an identity push until the answer names its instance, and the manager retries a
topology push until it is not skipped.

`research_state` is paged because the whole tree does not fit in one RCON frame once
enough of it is researched — the companion mod this stack replaced chunked its reports
at 4096 bytes for the same reason. Paging needs no snapshot: the manager unions what
it reads on every poll, so a technology that shifts across a page boundary and is
missed once is picked up on the next pass.

## The server list

There are no copies of another server's surface, so the game's remote view has nothing to
look at and no surface change to route on. The way across is one **Servers** button in the
mod-gui button flow, shown in both the normal and map/remote views. It opens one window that
lists the fleet in three sections — Planets, Space and Custom — with the current server
marked "You are here" and a Join button on every other row. A row with no address yet, or one
the manager reports offline, has its Join disabled. Rows show the live player count and the
manager's note when those fields are supplied. Escape, the close button and a second click on
Servers all close the window.

The vanilla space map is disabled (`disable_space_map`), because it would offer every planet
as a view with no surface behind it. The window is built only when opened and rebuilt only
when a field it displays changes; the one-second pass touches only windows that are already
open. The mod pushes `server_menu_open` over UDP when a player opens it, so the manager can
answer with fresh `set_server_status` calls.

**The address is the one a client dials.** Pointing a player at an RCON port produces
a prompt that reads perfectly correctly and a client that sits at "connecting" until
it gives up, with nothing logged anywhere. Game port, not RCON port.

## Startup pre-sync

Each server sends `connector_ready` once after a save loads, from its first tick. The manager
waits for every hosted instance, then pauses the fleet, dumps every connector with
`connector_state`, and applies the **planet hub's** state to the space counterpart: the hub,
the bay layout, the two request groups, the landing-pad list and the cargo. A connector
platform whose hub is gone is rebuilt first -- `connector_state` reports `hub=false` and the
manager treats it as a repair, not as the source. The live event-driven mirror resumes when
the sweep ends. The space server remains the source for the real fleet platforms; the
connector's source is the planet hub.

## The join rule

A planet server moves the joining body onto the surface it owns and leaves everything else
alone: no controller, character, editor, remote or inventory change, because each of those is a
world change the client did not make.

The space server is a viewer. It owns no body, so a join gets the game's remote controller
(no walking, no taking or changing items, blueprints still place as ghosts), and the body the
game created is queued for removal on the next window with nobody connected. Destroying it in
the join handler desynced joins (0.32.3), which is why it waits.

The remote controller is an *overlay* on a physical one, so leaving it returns the player to
that — and a bodyless player's physical controller is god mode. Leaving is therefore disabled,
which is load-bearing rather than a nicety.

A character in a save is only a body of that server when it stands on a surface the instance
owns: its planet, the custom surfaces the manager declared, or a platform on the space server.
The instance's topology entry names them, and `report().bodies` only names characters this
server actually holds.

## Chunks a join should not leave behind

The game creates a joining body at the force's spawn before the join rule can move it. If that
spawn is still on a planet this server does not own, the map generates a chunk there. Two
things deal with it:

- The spawn point is set to the owned surface at boot, before the foreign-surface cleanup, so
  new joins do not create the chunk at all.
- Once a minute, every chunk on a surface this instance does not own is deleted unless a body
  is standing in it. Nauvis cannot be deleted (the game refuses the primary surface), so chunks
  are the only tool there. `sweep_foreign()` runs a pass on demand.

Every second, a connected player standing somewhere this instance does not own is put back on
its surface, and the spawn point is re-asserted if it drifted.

## Faults

An error raised from an event handler quits the server, and the fleet's watchdog then stops
the other five. So no handler is allowed to raise: each one runs its work inside a wrapper
whose failure is a log line, and the writes inside the join and routing rules are wrapped
individually so one refused call does not skip the rest. The same applies to the two console
commands. A fault shows up as `[<instance>] <what> failed: <reason>` in the game log.

## Source layout

`control.lua` is the entry point and nothing else: it `require`s the runtime, which is a
package under `control/`, one file per concern.

| File | Holds |
|---|---|
| `control/state.lua` | constants, `storage`, identity, topology, the event queue, `report` |
| `control/convert.lua` | the crash site, owned surfaces, custom surfaces, the spawn point and the asteroid sweep |
| `control/chunks.lua` | chunks on surfaces this server does not own |
| `control/server.lua` | the join rule: which controller a player gets, and where their body is |
| `control/map.lua` | the server map: one Servers button and one window |
| `control/platforms.lua` | the fleet's platform copies, and the API probes |
| `control/research.lua` | the shared tech tree: report and apply |
| `control/events.lua` | every event handler |
| `control/rcon.lua` | the calls the node drives, and the two commands |

Modules use Factorio's `require`, resolved from the mod root
(`__server-connector-mod__.control.<name>`). One spelling per module: Factorio caches a
required file by the exact string it was asked for, so two spellings would load it twice,
and two copies of a module are two different beliefs. `require` cannot run inside an event
handler or a `remote.call`, so every require is at load. `scripts/release.py` ships
`control/` whole and syntax-checks every file in it before building.

## Install

The manager distributes it: it fetches the zip from this repository's GitHub release
and tells each node to install it before its server starts, so an install needs no
mod-portal credentials. Installing by hand works too — drop the zip in the server's
`mods/` directory and list it in `mods/mod-list.json`, or its startup settings are
ignored.

## Debugging

`control/debug.lua` holds one switch:

```lua
local DEBUG = true
```

While it is on, the mod narrates itself: the events and member indexes this build actually
has, the whole platform list every five seconds, every silo (once per build and whenever the
starter-pack request count changes), each platform that appears or disappears with all its
fields, every purge and resend decision, every mirror input and removal, every
`create_platform` entry and result, every join-rule decision, every event the mod handles,
every RCON call and every UDP push. Values are capped at 12 KB with a truncation marker.

Logging is local and changes no game state, so it is safe with players connected. Set
`DEBUG = false` for v1; nothing else in the mod reads a flag.

## Releasing

`info.json` carries the version, and the manager pins it in `manager/src/api/modset.go`. A
release is **two channels at once**, because they serve different clients:

| Channel | Who installs from it |
|---|---|
| GitHub release | the manager, onto every server |
| mod portal | a player's client when it syncs with a server |

```bash
export GITHUB_TOKEN=... MOD_PORTAL_KEY=...   # see agent_stuff/tokens.md
scripts/release.py --tag v0.36.53
```

The portal upload runs first: it is the half that fails on a stale key, and a GitHub-only
release is the one nobody can join. The script refuses if either token is missing.

A local fleet can still run without the GitHub release, because the manager prefers its own
copy of the exact archive; every other fleet cannot, and the manager logs
`drawing server-connector-mod answered 404` on each start until the release exists. That log
line is the reminder that the release step was skipped.

Verify both channels:

```bash
curl -sIL "https://github.com/NovaProtocol/server-connector-mod/releases/download/v0.36.53/server-connector-mod_0.36.53.zip" | head -1
curl -s https://mods.factorio.com/api/mods/server-connector-mod/full | jq -r '.releases[].version' | grep -x 0.36.53
```

## License

MIT, see [LICENSE](LICENSE).
