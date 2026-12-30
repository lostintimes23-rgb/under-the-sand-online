# How it works

```
 your PC                                              server PC
 ┌───────────────┐   UDP    ┌──────────┐  web socket  ┌─────────┐   UDP   ┌──────────────┐
 │ game + UTSNet │ ───────▶ │ launcher │ ───────────▶ │ gate.js │ ──────▶ │ game, without│
 │               │ ◀─────── │          │ ◀─────────── │         │ ◀────── │ a picture    │
 └───────────────┘          └──────────┘  (Cloudflare)└─────────┘         └──────────────┘
```

The game speaks UDP, and a Cloudflare tunnel carries only web traffic. So the launcher packs the game's packets into a web socket and the gate unpacks them. Nobody has to open a port.

| File | What it does |
|---|---|
| `launcher/Launcher.cs` | The launcher: window, mod downloads, the separate online copy of the game, sign-in, carrying the packets |
| `launcher/Host.cs` | "Host a server": the window, the game without a picture, the front door and the tunnel of a hosted server |
| `launcher/newworld.sav` | An empty new world, for servers that start fresh |
| `launcher/StartGuard.cs` | Prevents a crash that UE4SS can cause while the game starts, by holding the game for moments while UE4SS puts in its hook |
| `launcher/build-launcher.ps1` | Builds the launcher as one file |
| `launcher/mod/` | What goes next to the game: UE4SS and the UTSNet mod |
| `launcher/mod/Mods/UTSNet/Scripts/main.lua` | UTSNet, the multiplayer itself. The same file runs on the server and on every player's PC |
| `launcher/gate.js` | The front door of the server: who is online, accounts, mod downloads, the world, the game traffic. Also knows the codes of hosted servers |
| `launcher/ban.js`, `Kick or Ban.bat` | Kick and ban |
| `launcher/pm2-host.js` | Keeps the server's game running and restarts it when it hangs |

## Mods

The gate has a list (`mods.json`) of the server's mods with size and SHA-256. The launcher compares it with what you have:

1. The mod is in your own game already: it is linked, not downloaded.
2. It is missing and the server may hand it out: it is downloaded and kept only when the fingerprint is right.
3. It is missing and its maker does not want it handed out (`"share": false`): the launcher shows its `page`, so you can get it there.

Mods you have but the server doesn't are left out online, so everybody runs the same set.

## Accounts

On its first start the launcher makes a random secret. Each server gets a different number made from it, so one server can't use it on another. The gate keeps only a fingerprint of that number, together with the name.

## Servers that players host

The launcher runs the game a second time without a picture, and answers the same questions as `gate.js`. Both only listen on the host's own PC.

- **The code** is made from a random secret that stays on the host's PC, so nobody else can take over a code. The host's launcher keeps a line open to the main server, which finds the server by its code. This is only held in memory.
- **The way in:** the launcher opens a free Cloudflare tunnel. A new tunnel can take minutes until it works. Until then the main server passes the traffic on (`/r/CODE/...`); afterwards friends connect to the tunnel directly.
- **Safety:** `main.lua` is a program, so launchers only take it from the main server. Mods from a hosted server are only accepted when their fingerprint is on the main server's list. The main server passes on a few fixed questions, never web pages.

`UTS_RELAY=0` turns the passing on off, `UTS_RELAY_LINES` limits it (48 lines).

## Running a main server

To play with friends you do not need this: use **Host a server** in the launcher.

This is not a ready-made package yet, only the parts. You need a second copy of your own game with UTSNet in it, the mods in its `Paks` folder, a world save, [Node.js](https://nodejs.org) and something that makes the gate reachable, such as a Cloudflare tunnel. The settings are environment variables, read at the top of `gate.js` (`UTS_...`), `pm2-host.js` (`UTS_...`) and `main.lua` (`UTSNET_...`). Setting `UTS_KEY` gives the server a password.

### Kick and ban

Double-click `Kick or Ban.bat`, or:

```
node launcher/ban.js kick "Name"     out for 5 minutes
node launcher/ban.js ban "Name"      out until unbanned
node launcher/ban.js unban "Name"
node launcher/ban.js list
```

It works while people play. A ban holds for the account, and for the internet address it was seen on while the gate runs. Others in the same home are then kept out too.
