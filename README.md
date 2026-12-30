# Under the Sand Online

Play **UNDER the SAND REDUX** together: one shared desert, up to 16 players, and friends riding in your car.

**[⬇ Download the launcher](https://github.com/lostintimes23-rgb/under-the-sand-online/releases/latest)** · [Report a problem](https://github.com/lostintimes23-rgb/under-the-sand-online/issues/new/choose) · [How it works](docs/HOW-IT-WORKS.md) · [Changes](CHANGELOG.md)

![Four players in one Outback, and a side view of the driver and a back seat passenger](docs/images/four.png)

*Pictures from our test runs on the lowest graphics settings.*

> **This is an early test version.** It has been tested a lot on one PC, but not yet by many people over the internet. Expect bugs, and please report them.
>
> Unofficial fan project. Not connected with the developer of the game. **You need your own copy of the game on Steam.**

## Play

1. Install **UNDER the SAND REDUX** from Steam and let it update.
2. Download `Under.the.Sand.Online.exe` from the [latest release](https://github.com/lostintimes23-rgb/under-the-sand-online/releases/latest).
3. Open it, type a name, press **Play**.

That is all. The launcher downloads the mods the server uses (about 55 MB the first time), joins the server and makes your account. There is no sign-up and no password.

![The launcher window](docs/images/launcher.png)

**Windows says "Windows protected your PC"?** The launcher is not signed, so Windows does not know it. Click **More info**, then **Run anyway**. If you would rather not trust a download, the full source is here and you can [build it yourself](#build-it-yourself). That only goes for this blue window. If your antivirus says it found a virus or a trojan, do not switch it off or click past it: leave the file alone and [tell us](https://github.com/lostintimes23-rgb/under-the-sand-online/issues).

## Keys

| Key | What it does |
|---|---|
| **G** | Next to a car somebody drives: take a free passenger seat. Again: get out |
| **C** | Outside view, for drivers and passengers |
| **N** | The car menu mod. Cars you spawn appear for everybody |

Everything else is the same as in the normal game.

## What is shared

- Players, with the game's own characters and animations
- Cars, their parts, and riding along. The Outback and the Huntress seat four, most other cars two
- Cars spawned from the car menu, including modded cars
- Travelling through tunnels to the next region, together and in the same seats
- The world, which is kept on the server

Your money and health are saved on the server under your account. New players start with $2,500.

## Good to know

- **A tunnel takes everybody along.** The whole server moves to the next region together.
- **Your normal game is not changed.** Online play uses its own separate copy (made with links, so it takes little extra space where possible). Your saves, settings and mods stay as they are. The launcher only reads your newest save, for the look of your character.
- **Always start online play from the launcher.** Starting from Steam gives you the normal game.
- **Moving to another PC:** press **My account**, copy the code and paste it into the launcher there. Keep the code secret: whoever has it has your account.

## Known problems

- The game itself sometimes crashes while it starts (about 2 in 100 starts, also without mods). The launcher starts it again by itself.
- Not properly tested yet: trailers in tunnels, four people in the Huntress, very long sessions, many players over the internet.
- If the server is off, the launcher shows it as `offline`. It runs on a home PC, so it is not always on.

## Something doesn't work?

| The launcher says | What to do |
|---|---|
| I can't find Under the Sand on this PC | Install the game through Steam |
| Your game has a different version than this server | Update the game in Steam. If it is up to date, the server still has to be updated |
| Somebody else already plays as ... | Pick another name |
| The server is not ready yet | Wait a minute and press Play again |
| You have been removed from this server | Ask the server owner |

Otherwise [report it](https://github.com/lostintimes23-rgb/under-the-sand-online/issues/new/choose) and add the two log files from `%LOCALAPPDATA%\UnderTheSandOnline`: `launcher.log` and `game.log`. **Do not share `settings.json`**, your account code is in it.

**Uninstall:** delete the launcher and the folder `%LOCALAPPDATA%\UnderTheSandOnline`. If your game is on another drive, also delete `UnderTheSandOnline` at the top of that drive. Copy your account code first if you want to come back.

## Privacy and safety

- The server gets your name, a number made from your account code, and what you do in the game. Your internet address is used to connect and to keep banned players out. The server doesn't write it to a file. The connection runs through Cloudflare.
- The names of players who are online can be seen by anybody with the launcher.
- The launcher updates its online mod from the server built into it. Servers you add by hand can not send it program code, but they can send mod files (`.pak`), so only add servers you trust.

## Build it yourself

On Windows, no extra tools needed (it uses the compiler that comes with Windows):

```powershell
git clone https://github.com/lostintimes23-rgb/under-the-sand-online
cd under-the-sand-online
powershell -ExecutionPolicy Bypass -File launcher\build-launcher.ps1
```

The result is `share\Under the Sand Online.exe`. Use `-Address https://your.server` to build one for another server.

What each file does is in [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md).

## Credits

- **UNDER the SAND** and everything in it belongs to its developer. No game files are in this repository.
- **[UE4SS](https://github.com/UE4SS-RE/RE-UE4SS)** runs the mod. It is included under the MIT License, see [UE4SS-LICENSE.txt](UE4SS-LICENSE.txt).
- **[UTS-Coop](https://github.com/mikhailmironenko84-dotcom/UTS-Coop)** by n1shtyak69, the two-player co-op mod, was a useful reference.
- **The mods on the server** belong to their makers: Baron's Under the Tweaks and Fixes, UTTAF Vehicle Book, Road Rituals, Camper Mini, Sierra 98, Wagon, and Kangaroo's patches. UMR (Universal Music Radio) is there too. None of them are in this repository; the launcher gets them from the server.

**Are you the maker of one of these mods?** If you want your mod credited differently, or not handed out by the server, [open an issue](https://github.com/lostintimes23-rgb/under-the-sand-online/issues/new/choose) and it will be changed. The launcher can send players to your own download page instead.

## License

No license has been chosen for this project's own code yet. You are welcome to read it and build it for yourself; please ask before you reuse it elsewhere.
