// Keep the Unreal process as a child so PM2 can observe crashes and stop it cleanly.
const { spawn } = require('child_process');
const path = require('path');

const root = path.resolve(__dirname, '..');
const gameDir = process.env.UTS_GAME_CWD || path.join(root, 'server', 'UnderTheSandREDUX', 'Binaries', 'Win64');
const exe = process.env.UTS_GAME_EXE || path.join(gameDir, 'UnderTheSandREDUX-Win64-Shipping.exe');
const userdir = process.env.UTS_GAME_USERDIR || path.join(root, 'data_server');
const args = [
  `-userdir=${userdir}`,
  '-nullrhi',
  '-nosound',
  '-unattended',
  '-nosplash',
];
// The game folder has steam_appid.txt, so without this the headless server signs in to Steam as your copy of the
// game and Steam then refuses to start the game for you. -nosteam keeps the server off Steam (it joins by IP
// through the gate, not through Steam). Set UTS_USE_STEAM=1 to go back to the old behaviour.
const fs = require('fs');
const useSteam = process.env.UTS_USE_STEAM === '1';
// -nosteam alone was not enough on the test PC: Steam still showed the game as running. steam_appid.txt next to the exe
// is what lets any Steam call inside the game attach to Steam outside the Steam launcher, so the server copy keeps it
// switched off (renamed to steam_appid.txt.off). UTS_USE_STEAM=1 puts it back.
const appid = path.join(gameDir, 'steam_appid.txt'), appidOff = appid + '.off';
const childEnv = { ...process.env };
if (!useSteam) {
  args.push('-nosteam');
  try { if (fs.existsSync(appid)) { if (fs.existsSync(appidOff)) fs.unlinkSync(appidOff); fs.renameSync(appid, appidOff); } } catch (e) { console.error(`[uts-server] could not switch off ${appid}: ${e.message}`); }
  for (const k of ['SteamAppId', 'SteamGameId', 'SteamOverlayGameId']) delete childEnv[k];
} else {
  try { if (!fs.existsSync(appid) && fs.existsSync(appidOff)) fs.renameSync(appidOff, appid); } catch (e) { console.error(`[uts-server] could not restore ${appid}: ${e.message}`); }
}

if (!require('fs').existsSync(exe)) {
  console.error(`[uts-server] game executable missing: ${exe}`);
  process.exit(1);
}

console.log(`[uts-server] launching game process from ${gameDir}`);
// the log only ever grew (25 MB in two days): start a new one now and then, the one before is kept
try { const f = process.env.UTSNET_LOG; if (f && fs.existsSync(f) && fs.statSync(f).size > 50e6) { if (fs.existsSync(f + '.old')) fs.unlinkSync(f + '.old'); fs.renameSync(f, f + '.old'); } } catch (e) { console.error(`[uts-server] log not renewed: ${e.message}`); }
const game = spawn(exe, args, {
  cwd: gameDir,
  env: childEnv,
  stdio: 'ignore',
  windowsHide: true,
});

// Watchdog: the mod writes status.json every 3 s while the world runs (not while it loads or changes region). A game that is still
// running but has said nothing, or "not ready", for HANG seconds is stuck: end it, PM2 starts a new one from the last save.
const HANG = +(process.env.UTS_HANG_S || 240), statusFile = process.env.UTSNET_HANDS && path.join(process.env.UTSNET_HANDS, 'status.json'); let good = Date.now(), looked = Date.now();
if (statusFile && HANG > 0) setInterval(() => {
  const now = Date.now(); if (now - looked > 60000) good = now; looked = now; // the PC was asleep
  try { if (fs.statSync(statusFile).mtimeMs > now - 20000 && JSON.parse(fs.readFileSync(statusFile, 'utf8')).ready) good = now; } catch {}
  if (!stopping && !finished && now - good > HANG * 1000) { good = now; note(`watchdog: the server has not been ready for ${HANG} s; restarting it`); game.kill(); }
}, 5000);

let stopping = false;
let finished = false;
function stop() {
  if (stopping || finished) return;
  stopping = true;
  console.log('[uts-server] stopping game process');
  if (!game.kill()) return;
  const timeout = setTimeout(() => {
    if (!finished) {
      console.error('[uts-server] game did not stop after PM2 signal');
      process.exit(1);
    }
  }, 12000);
  timeout.unref();
}

process.on('SIGINT', stop);
process.on('SIGTERM', stop);
game.on('error', error => {
  finished = true;
  console.error(`[uts-server] could not launch game: ${error.message}`);
  process.exit(1);
});
game.on('spawn', () => { guard(game.pid); console.log(`[uts-server] game pid ${game.pid}`); note(`launching game pid ${game.pid} with ${args.join(' ')}; Steam ${useSteam ? 'on' : 'off (steam_appid.txt switched off)'}`); });
// The mod loader can crash the game while it starts (see StartGuard.cs). The guard stops that; without it the game starts as before.
function guard(pid) {
  const file = path.join(__dirname, 'StartGuard.exe'); if (!require('fs').existsSync(file)) return;
  try { spawn(file, [String(pid), process.env.UTSNET_LOG || '-'], { stdio: 'ignore', windowsHide: true }).on('error', e => note(`start guard could not run: ${e.message}`)); } catch (e) { note(`start guard could not run: ${e.message}`); }
}
// Put the exit into the UTSNet log too, so a crash shows up between the travel trace lines (0xC0000005 is an
// access violation).
function note(text) {
  const file = process.env.UTSNET_LOG; if (!file) return;
  const t = new Date(); const p = n => String(n).padStart(2, '0');
  try { require('fs').appendFileSync(file, `${p(t.getHours())}:${p(t.getMinutes())}:${p(t.getSeconds())} PM2 host: ${text}\n`); } catch {}
}
game.on('exit', (code, signal) => {
  finished = true;
  const hex = typeof code === 'number' ? ' (0x' + (code >>> 0).toString(16).toUpperCase() + ')' : '';
  note(stopping ? `game process stopped (${signal || code || 0})` : `game process exited unexpectedly, code ${code}${hex}${signal ? ' signal ' + signal : ''}; PM2 will start a new one`);
  if (stopping) {
    console.log(`[uts-server] game stopped (${signal || code || 0})`);
    process.exit(0);
  }
  console.error(`[uts-server] game exited unexpectedly (${signal || code || 'unknown'})`);
  process.exit(code && code > 0 ? code : 1);
});
