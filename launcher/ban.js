// Removes players from the server. The gate reads bans.json every second, so this works while people play.
//   node launcher/ban.js ban "Name"      out until you unban them
//   node launcher/ban.js kick "Name"     out for 5 minutes
//   node launcher/ban.js unban "Name"
//   node launcher/ban.js list
const fs = require('fs'), path = require('path');
const root = process.env.UTS_ROOT || path.join(__dirname, '..');
const file = process.env.UTS_BANS || path.join(root, 'bans.json'), accFile = process.env.UTS_ACCOUNTS || path.join(root, 'accounts.json');
const read = (f, d) => { try { return JSON.parse(fs.readFileSync(f)); } catch (e) { if (e.code === 'ENOENT') return d; console.log('Can not read ' + f + ': ' + e.message); process.exit(1); } };
const [what, ...rest] = process.argv.slice(2), name = rest.join(' ').trim(), low = name.toLowerCase();
let bans = read(file, []).filter(b => !b.until || b.until > Date.now());
const save = () => { fs.writeFileSync(file + '.new', JSON.stringify(bans, null, 1)); fs.renameSync(file + '.new', file); };
if (what === 'list') { console.log(bans.length ? bans.map(b => b.name + (b.until ? '   (kicked until ' + new Date(b.until).toLocaleTimeString() + ')' : '   (banned ' + b.since + ')')).join('\n') : 'Nobody is banned.'); process.exit(); }
if (!name || !['ban', 'kick', 'unban'].includes(what)) { console.log('Use: ban "Name", kick "Name", unban "Name" or list'); process.exit(1); }
if (what === 'unban') { const n = bans.length; bans = bans.filter(b => b.name.toLowerCase() !== low); save(); console.log(bans.length < n ? name + ' can play again.' : name + ' was not banned.'); process.exit(); }
const hit = Object.entries(read(accFile, {})).find(([, a]) => a && String(a.name).toLowerCase() === low);
if (!hit) { console.log('There is no player called "' + name + '".'); process.exit(1); }
bans = bans.filter(b => b.account !== hit[0]);
bans.push({ name: hit[1].name, account: hit[0], since: new Date().toISOString().slice(0, 10), ...(what === 'kick' ? { until: Date.now() + 300000 } : {}) });
save(); console.log(hit[1].name + (what === 'kick' ? ' is out for 5 minutes.' : ' is banned.'));
