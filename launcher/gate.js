// The front door of the Under the Sand server: tells who is online, hands out the newest world file and carries the game traffic
// (the game speaks UDP, a Cloudflare tunnel only carries web traffic, so the packets travel inside a web socket).
const http = require('http'), fs = require('fs'), path = require('path'), dgram = require('dgram'), crypto = require('crypto');
const root = process.env.UTS_ROOT || path.join(__dirname, '..');
const PORT = +(process.env.UTS_GATE_PORT || 8930), GAME = +(process.env.UTS_GAME_PORT || 7777), KEY = process.env.UTS_KEY || '';
const hands = process.env.UTS_HANDS || root, save = process.env.UTS_SAVE || path.join(root, 'data_server/Saved/SaveGames/UTSR_SaveSlot_1.sav');
const mods = JSON.parse(fs.readFileSync(path.join(root, 'mods.json')));
// UTS_SHARE_MODS=1: players who miss a mod download it from here. Only paks listed in mods.json are ever sent, found by
// their fingerprint, never by a path from outside. A mod with "share": false in mods.json is left out (its maker does
// not allow passing it on); the launcher then names it, with its "page" if there is one. The game itself is never sent.
const SHARE = process.env.UTS_SHARE_MODS === '1', paks = path.join(root, 'server/UnderTheSandREDUX/Content/Paks');
const shared = m => SHARE && m.share !== false && /^[\w .\-]+_P\.pak$/.test(m.file);
// the fingerprint of our own mod, so a player with another UTSNet version is told so instead of joining broken
const net = () => { try { return crypto.createHash('sha256').update(fs.readFileSync(path.join(__dirname, 'mod/Mods/UTSNet/Scripts/main.lua'))).digest('hex'); } catch { return ''; } };
const log = s => console.log(new Date().toISOString(), s);
// MAX is the player count the gate advertises. Lines get headroom: during a region change every player opens a
// new line before the old one has timed out, so 16 players can briefly hold 32 lines.
let open = 0; const MAX = Math.max(1, +(process.env.UTS_MAX_PLAYERS || 16)), LINES = MAX * 2;
const status = () => { try { const s = JSON.parse(fs.readFileSync(path.join(hands, 'status.json'))); s.ready = s.ready && Date.now() / 1000 - s.at < 20; return s; } catch { return { ready: false, players: [] }; } };
const allowed = req => { if (!KEY) return true; const a = Buffer.from(String(req.headers['x-key'] || '')), b = Buffer.from(KEY); return a.length === b.length && crypto.timingSafeEqual(a, b); };
// Accounts without passwords: a launcher makes a secret once and keeps it. Here only its fingerprint is kept, with the name that
// belongs to it, so nobody else can play under that name. Changing your name frees the old one.
const accFile = process.env.UTS_ACCOUNTS || path.join(root, 'accounts.json'); let accounts = Object.create(null); const newBy = new Map();
try { for (const [k, a] of Object.entries(JSON.parse(fs.readFileSync(accFile)) || {})) if (a && typeof a.name === 'string') accounts[k] = a; } catch (e) {
  if (e.code !== 'ENOENT') { const kept = accFile + '.bad-' + Date.now(); try { fs.copyFileSync(accFile, kept); } catch {} log('accounts.json is not readable, kept as ' + kept + ', starting a new list: ' + e.message); } } // names come back by themselves at the next Play; money is not in here
// Kicked and banned players (ban.js writes bans.json). A ban holds for the account, and for the internet address it was seen on
// while this gate runs, so a new account from the same place does not help. Addresses are only held in memory, never written down.
const banFile = process.env.UTS_BANS || path.join(root, 'bans.json'); let bans = [], banStamp = 0; const seenAt = new Map(), lines = new Set();
const print = id => crypto.createHash('sha256').update(id).digest('hex'), from = req => String(req.headers['cf-connecting-ip'] || '');
const banned = (me, ip) => bans.some(b => (!b.until || b.until > Date.now()) && (b.account === me || (ip && (seenAt.get(b.account) || new Set()).has(ip))));
const readBans = () => { try { let t = 0; try { t = fs.statSync(banFile).mtimeMs; } catch {} if (t !== banStamp) { const l = t ? JSON.parse(fs.readFileSync(banFile)) : []; if (Array.isArray(l)) bans = l.filter(b => b && typeof b.account === 'string'); banStamp = t; log('bans: ' + bans.length); } } catch (e) { if (banStamp !== -1) log('bans.json is not readable, the old bans stay: ' + e.message); banStamp = -1; }
  for (const l of [...lines]) if (banned(l.me, l.ip)) { log('line of a removed player closed'); l.end(); } };
readBans(); setInterval(readBans, 1000);
const saw = (me, ip) => { if (!ip) return; if (seenAt.size > 5000) seenAt.clear(); const s = seenAt.get(me) || new Set(); if (s.size < 20) s.add(ip); seenAt.set(me, s); };
const account = (req, res) => {
  const no = (c, s) => { res.statusCode = c; res.end(s); }; const id = String(req.headers['x-account'] || ''); let name = ''; try { name = decodeURIComponent(String(req.headers['x-name'] || '')).trim(); } catch {}
  if (!/^[0-9a-f]{32}$/.test(id) || !/^[\p{L}\p{N}_ \-]{1,20}$/u.test(name)) return no(400, 'bad name');
  const me = print(id), low = name.toLowerCase(), day = new Date().toISOString().slice(0, 10);
  if (banned(me, from(req))) return no(403, 'banned');
  for (const [k, a] of Object.entries(accounts)) if (k !== me && a.name.toLowerCase() === low) return no(409, 'taken');
  if (!accounts[me]) { // a limit, so nobody can grab all the names
    const key = day + ' ' + (from(req) || 'here'), n = newBy.get(key) || 0; if (n >= 10) return no(429, 'too many'); if (newBy.size > 5000) newBy.clear(); newBy.set(key, n + 1); accounts[me] = { since: day }; log('new account'); }
  if (accounts[me].name !== name || accounts[me].seen !== day) { accounts[me].name = name; accounts[me].seen = day; try { fs.writeFileSync(accFile + '.new', JSON.stringify(accounts, null, 1)); fs.renameSync(accFile + '.new', accFile); } catch (e) { log('accounts.json could not be written: ' + e.message); } }
  saw(me, from(req)); res.end('ok');
};
// One bad request must never end the gate: all players' lines run through it.
process.on('uncaughtException', e => log('error, the gate goes on: ' + (e && e.stack || e))); process.on('unhandledRejection', e => log('error, the gate goes on: ' + e));
const server = http.createServer((req, res) => {
  const url = req.url.split('?')[0], json = o => { res.setHeader('content-type', 'application/json'); res.end(JSON.stringify(o)); };
  if (req.method !== 'GET') { res.statusCode = 405; return res.end(); }
  if (url === '/info') return json({ name: process.env.UTS_NAME || 'Under the Sand Online', locked: !!KEY, max: MAX, ...status(), mods: mods.mods.length });
  if (!allowed(req)) { res.statusCode = 403; return res.end('wrong password'); }
  if (url === '/account') return account(req, res);
  if (url === '/mods') return json({ ...mods, net: net(), mods: mods.mods.map(m => ({ ...m, share: shared(m) })) });
  if (url === '/net') return fs.readFile(path.join(__dirname, 'mod/Mods/UTSNet/Scripts/main.lua'), (e, d) => { if (e) { res.statusCode = 503; return res.end(); } res.setHeader('content-type', 'application/octet-stream'); res.end(d); }); // our own mod, for launchers that have an older one
  if (url.startsWith('/mod/')) {
    const m = mods.mods.find(x => x.sha256 === url.slice(5)); if (!m || !shared(m)) { res.statusCode = 404; return res.end(); }
    const file = path.join(paks, m.file);
    return fs.stat(file, (e, st) => {
      if (e || st.size !== m.size) { log('mod not served, file differs from mods.json: ' + m.file); res.statusCode = 503; return res.end(); }
      res.setHeader('content-type', 'application/octet-stream'); res.setHeader('content-length', st.size); log('sending mod ' + m.file);
      fs.createReadStream(file).on('error', () => res.destroy()).pipe(res);
    });
  }
  if (url === '/world') { if (!status().ready) { res.statusCode = 503; return res.end('not ready'); } return fs.readFile(save, (e, d) => { if (e) { res.statusCode = 503; return res.end(); } res.end(d); }); }
  res.statusCode = 404; res.end();
});
// small web socket: only binary messages, one per game packet
const frame = (d, op = 2) => { const h = d.length < 126 ? Buffer.from([0x80 | op, d.length]) : d.length < 65536 ? Buffer.from([0x80 | op, 126, d.length >> 8, d.length & 255]) : Buffer.concat([Buffer.from([0x80 | op, 127, 0, 0, 0, 0]), Buffer.from([d.length >>> 24, (d.length >> 16) & 255, (d.length >> 8) & 255, d.length & 255])]); return Buffer.concat([h, d]); };
server.on('upgrade', (req, sock) => {
  sock.on('error', () => {}); // first of all: without this a visitor whose connection breaks while he is being refused ends the gate, and with it everybody's game
  if (req.url !== '/play' || !req.headers['sec-websocket-key'] || !allowed(req) || open >= LINES) return sock.end('HTTP/1.1 403 Forbidden\r\n\r\n');
  const id = String(req.headers['x-account'] || ''), me = print(id), ip = from(req); // the launcher says whose line it is, so a player can be removed
  if (!/^[0-9a-f]{32}$/.test(id) || banned(me, ip)) return sock.end('HTTP/1.1 403 Forbidden\r\n\r\n');
  saw(me, ip); open++; sock.setNoDelay(true);
  sock.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + crypto.createHash('sha1').update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64') + '\r\n\r\n');
  const udp = dgram.createSocket('udp4'); let buf = Buffer.alloc(0), last = Date.now(), done = false, ready = false; const early = [];
  // A connected UDP socket throws if it sends before 'connect' has fired, which took the whole gate down. Hold
  // the first packets until then.
  const toGame = b => { if (!ready) { if (early.length < 64) early.push(b); return; } try { udp.send(b, () => {}); } catch (e) { log('udp send failed: ' + e.message); } };
  const end = () => { if (done) return; done = true; open--; lines.delete(line); clearInterval(tick); try { udp.close(); } catch {} sock.destroy(); log('line closed, ' + open + ' open'); };
  const line = { me, ip, end }; lines.add(line);
  const tick = setInterval(() => { if (Date.now() - last > 60000) end(); else sock.write(frame(Buffer.alloc(0), 9)); }, 20000);
  udp.on('message', m => { if (!done && sock.writableLength < 262144) sock.write(frame(m)); }); udp.on('error', () => {}); udp.on('connect', () => { ready = true; while (early.length) toGame(early.shift()); }); udp.connect(GAME, '127.0.0.1');
  log('line opened, ' + open + ' open of ' + LINES);
  sock.on('data', d => {
    last = Date.now(); buf = buf.length ? Buffer.concat([buf, d]) : d;
    for (;;) {
      if (buf.length < 2) return; const op = buf[0] & 15, masked = buf[1] & 128; let n = buf[1] & 127, p = 2;
      if (n === 127 || !masked) return end(); if (n === 126) { if (buf.length < 4) return; n = buf.readUInt16BE(2); p = 4; }
      if (n > 4096) return end(); if (buf.length < p + 4 + n) return;
      const m = buf.subarray(p, p + 4), b = Buffer.from(buf.subarray(p + 4, p + 4 + n)); for (let i = 0; i < n; i++) b[i] ^= m[i & 3]; buf = buf.subarray(p + 4 + n);
      if (op === 8) return end(); if (op === 9) sock.write(frame(b, 10)); else if (op === 2 && n) toGame(b);
    }
  });
  sock.on('close', end); sock.on('error', end);
});
server.on('error', e => { log('gate cannot listen: ' + e.message); process.exit(1); });
server.listen(PORT, '127.0.0.1', () => log('gate on ' + PORT));
