// Under the Sand Online: server list, friends, mod check, own game copy and the line to the server.
using System; using System.Collections.Generic; using System.Diagnostics; using System.Drawing; using System.IO; using System.Linq; using System.Net; using System.Net.Sockets; using System.Net.WebSockets;
using System.Runtime.InteropServices; using System.Security.Cryptography; using System.Text; using System.Text.RegularExpressions; using System.Threading; using System.Threading.Tasks; using System.Web.Script.Serialization; using System.Windows.Forms;
using D = System.Collections.Generic.Dictionary<string, object>;

static class Core {
  public static readonly string Home = AppDomain.CurrentDomain.BaseDirectory, Data = Environment.GetEnvironmentVariable("UTS_DATA") ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "UnderTheSandOnline");
  static readonly JavaScriptSerializer J = new JavaScriptSerializer { MaxJsonLength = 1 << 24 };
  public static D Cfg; public static Action<string> Say = s => { };
  // Everything the launcher needs is inside this one file: the mod files (mod.zip) and the server address (start.json)
  static readonly string Mod = Path.Combine(Data, "mod"); static string[] ours = new string[0];
  public static byte[] Inside(string name) { using (var i = System.Reflection.Assembly.GetExecutingAssembly().GetManifestResourceStream(name)) { if (i == null) return null; using (var m = new MemoryStream()) { i.CopyTo(m); return m.ToArray(); } } }
  static void Unpack() {
    var zip = Inside("mod.zip"); if (zip == null) throw new Exception("This launcher file is damaged. Get it again from the server owner."); string id; using (var h = SHA256.Create()) id = BitConverter.ToString(h.ComputeHash(zip)); var mark = Path.Combine(Data, "mod.version");
    if (File.Exists(mark) && File.ReadAllText(mark) == id && File.Exists(Path.Combine(Mod, "UE4SS.dll")) && File.Exists(Path.Combine(Mod, Lua))) return;
    using (var z = new System.IO.Compression.ZipArchive(new MemoryStream(zip))) foreach (var e in z.Entries) { if (e.Name == "") continue; var t = Path.GetFullPath(Path.Combine(Mod, e.FullName)); if (!t.StartsWith(Mod + "\\")) continue;
      Directory.CreateDirectory(Path.GetDirectoryName(t)); using (var i = e.Open()) using (var o = File.Create(t)) i.CopyTo(o); }
    File.WriteAllText(mark, id);
  }
  const string Lua = @"Mods\UTSNet\Scripts\main.lua";
  // A new mod version comes by itself, but only from the main server built into this launcher: the mod is a program, so a server of somebody else can't send one
  static void Update(D server, string sha) {
    var lua = Path.Combine(Mod, Lua); if (sha == "" || sha == Hash(lua)) return;
    if (!Ours(server)) { server = main; string now = null; try { now = "" + Json(main, "/mods")["net"]; } catch (Exception) { } if (now != sha) throw new Exception("This server has another version of the online mod. Ask its owner to stop it and start it again, that brings the newest version."); }
    Log("Updating the online mod..."); var d = Get(server, "/net", 20000); string got; using (var h = SHA256.Create()) got = BitConverter.ToString(h.ComputeHash(d)).Replace("-", "").ToLower();
    if (got != sha) throw new Exception("The update did not arrive in one piece. Press Play again."); File.WriteAllBytes(lua + ".new", d); File.Delete(lua); File.Move(lua + ".new", lua);
  }
  public static void Log(string s) { try { File.AppendAllText(Path.Combine(Data, "launcher.log"), DateTime.Now.ToString("HH:mm:ss ") + s + "\r\n"); } catch { } Say(s); }
  public static void Load() {
    Directory.CreateDirectory(Data); var f = Path.Combine(Data, "settings.json");
    try { Cfg = J.Deserialize<D>(File.ReadAllText(f)); } catch { Cfg = null; }
    D start = null; try { start = J.Deserialize<D>(Encoding.UTF8.GetString(Inside("start.json"))); main = ((System.Collections.IEnumerable)start["servers"]).Cast<D>().First(); ours = ((System.Collections.IEnumerable)start["servers"]).Cast<D>().Select(x => ("" + x["address"]).TrimEnd('/')).Concat(new[] { "http://127.0.0.1:8931" }).ToArray(); } catch { }
    if (Cfg == null) Cfg = start ?? new D();
    if (!Cfg.ContainsKey("account") || !IsCode("" + Cfg["account"])) { var k = new byte[16]; using (var g = new RNGCryptoServiceProvider()) g.GetBytes(k); Cfg["account"] = BitConverter.ToString(k).Replace("-", "").ToLower(); fresh = true; }
    if (!Cfg.ContainsKey("name")) Cfg["name"] = ""; if (!Cfg.ContainsKey("servers")) Cfg["servers"] = new object[0]; if (!Cfg.ContainsKey("friends")) Cfg["friends"] = new object[0];
    if (fresh) Store();
  }
  // The account of this player: a secret made on the first start and kept on this PC. Every server gets its own number made from it, so one server can't use it on another
  static bool fresh; public static bool IsCode(string c) { return Regex.IsMatch(c, "^[0-9a-f]{32}$"); }
  public static string Account(D server) { var a = ("" + server["address"]).TrimEnd('/').ToLower(); if (ours.Contains(a, StringComparer.OrdinalIgnoreCase)) a = "under the sand online"; if (CodeOf(server) != "") a = "code|" + CodeOf(server); using (var h = SHA256.Create()) return BitConverter.ToString(h.ComputeHash(Encoding.UTF8.GetBytes(Cfg["account"] + "|" + a))).Replace("-", "").ToLower().Substring(0, 32); }
  public static void SignIn(D server) {
    var r = (HttpWebRequest)WebRequest.Create((string)server["address"] + "/account"); r.Timeout = 8000; r.UserAgent = "UnderTheSandOnline"; r.Proxy = null; r.Headers["x-account"] = Account(server); r.Headers["x-name"] = Uri.EscapeDataString("" + Cfg["name"]);
    if (server.ContainsKey("key") && "" + server["key"] != "") r.Headers["x-key"] = "" + server["key"];
    try { using (r.GetResponse()) { } } catch (WebException e) { var a = e.Response as HttpWebResponse; int c = a == null ? 0 : (int)a.StatusCode;
      if (c == 403) throw new Exception("This server does not let you in: the password is wrong, or its owner removed you."); if (c == 409) throw new Exception("Somebody else already plays as \"" + Cfg["name"] + "\". Pick another name."); if (c == 429) throw new Exception("Too many new players from your address today. Try again tomorrow."); if (c == 400) throw new Exception("That name can't be used. Use letters, numbers and spaces, 20 at most."); if (c != 404) throw; } // 404: an older server without accounts
  }
  public static void Store() { File.WriteAllText(Path.Combine(Data, "settings.json"), J.Serialize(Cfg)); }
  public static List<D> Servers() { return ((System.Collections.IEnumerable)Cfg["servers"]).Cast<object>().Select(o => o as D).Where(o => o != null).ToList(); }
  public static List<string> Friends() { return ((System.Collections.IEnumerable)Cfg["friends"]).Cast<object>().Select(o => "" + o).ToList(); }
  public static byte[] Get(D s, string path, int ms = 8000) {
    var r = (HttpWebRequest)WebRequest.Create((string)s["address"] + path); r.Timeout = ms; r.ReadWriteTimeout = 30000; r.UserAgent = "UnderTheSandOnline"; r.Proxy = null;
    if (s.ContainsKey("key") && "" + s["key"] != "") r.Headers["x-key"] = "" + s["key"];
    using (var a = r.GetResponse()) using (var i = a.GetResponseStream()) using (var m = new MemoryStream()) { var b = new byte[65536]; int n; while ((n = i.Read(b, 0, b.Length)) > 0) { m.Write(b, 0, n); if (m.Length > 200 << 20) throw new Exception("The answer of the server is too big."); } return m.ToArray(); }
  }
  public static D Json(D s, string path) { return J.Deserialize<D>(Encoding.UTF8.GetString(Get(s, path))); }
  public static D Parse(string t) { return J.Deserialize<D>(t); } public static string Text(object o) { return J.Serialize(o); }
  public static List<D> List(object o) { var l = o as System.Collections.IEnumerable; return l == null ? new List<D>() : l.Cast<object>().Select(x => x as D).Where(x => x != null).ToList(); }

  // ---- servers of other players. Each has a code; the main server (built into this launcher) knows at which address the code is right now
  static D main; public static string Main { get { return "" + main["address"]; } } public static bool Ours(D s) { return ours.Contains(("" + s["address"]).TrimEnd('/'), StringComparer.OrdinalIgnoreCase); }
  public static string CodeOf(D s) { return s.ContainsKey("code") ? "" + s["code"] : ""; } public static string Id(D s) { var c = CodeOf(s); return c != "" ? c : "" + s["address"]; }
  public static string AsCode(string t) { var m = Regex.Match(t.Trim().ToUpper(), "^([2-9A-HJKMNP-Z]{5})[ -]?([2-9A-HJKMNP-Z]{5})$"); return m.Success ? m.Groups[1].Value + "-" + m.Groups[2].Value : ""; }
  public static string Ask(string path, Dictionary<string, string> head) { var r = (HttpWebRequest)WebRequest.Create((string)main["address"] + path); r.Timeout = 8000; r.UserAgent = "UnderTheSandOnline"; r.Proxy = null; if (head != null) foreach (var h in head) r.Headers[h.Key] = h.Value; using (var a = r.GetResponse()) using (var i = new StreamReader(a.GetResponseStream())) return i.ReadToEnd(); }
  // Fills in the address of a server with a code: its own tunnel when that works, else the way through the main server. False when it is off
  static bool Find(D s, bool pass) { var c = CodeOf(s); if (Host.Running && c == Host.Code) { s["address"] = "http://127.0.0.1:" + Host.Port; return true; } string f;
    try { f = "" + Parse(Ask("/find/" + c, null))["url"]; } catch (WebException e) { var x = e.Response as HttpWebResponse; if (x != null && x.StatusCode == HttpStatusCode.NotFound) s["address"] = ""; return ("" + s["address"]).StartsWith("https://"); }
    s["address"] = !pass && Regex.IsMatch(f, @"^https://[a-z0-9\-]+\.trycloudflare\.com$") ? f : main["address"] + "/r/" + c; return true; }
  public static D Info(D s) { if (CodeOf(s) == "") return Json(s, "/info"); for (int n = 0; ; n++) { if (!Find(s, n > 0)) throw new Exception("offline"); try { var i = Json(s, "/info"); if (!i.ContainsKey("code") || "" + i["code"] != CodeOf(s)) throw new Exception("another server"); return i; } catch (Exception) { if (n > 0) throw; } } }
  // The mods and the mod version of the main server. The last answer is kept, so a server can also be hosted while the main one is off
  public static D Official() { var f = Path.Combine(Data, "mods.json"); try { var l = Json(main, "/mods"); File.WriteAllText(f, Text(l)); return l; } catch (Exception) { try { return Parse(File.ReadAllText(f)); } catch (Exception) { throw new Exception("The main server can't be reached for the list of mods. Try again later."); } } }

  // ---- the game of this player
  public static string FindGame() {
    if (Cfg.ContainsKey("game") && File.Exists(Path.Combine("" + Cfg["game"], @"UnderTheSandREDUX\Binaries\Win64\UnderTheSandREDUX-Win64-Shipping.exe"))) return "" + Cfg["game"];
    var steam = "" + Microsoft.Win32.Registry.GetValue(@"HKEY_CURRENT_USER\Software\Valve\Steam", "SteamPath", ""); if (steam == "") return null;
    var libs = new List<string> { steam }; try { foreach (Match m in Regex.Matches(File.ReadAllText(Path.Combine(steam, @"steamapps\libraryfolders.vdf")), "\"path\"\\s+\"([^\"]+)\"")) libs.Add(m.Groups[1].Value.Replace(@"\\", @"\")); } catch { }
    foreach (var l in libs) { var acf = Path.Combine(l, @"steamapps\appmanifest_1062960.acf"); if (!File.Exists(acf)) continue; var m = Regex.Match(File.ReadAllText(acf), "\"installdir\"\\s+\"([^\"]+)\""); if (m.Success) { var p = Path.GetFullPath(Path.Combine(l, @"steamapps\common", m.Groups[1].Value)); if (Directory.Exists(p)) return p; } }
    return null;
  }
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CreateHardLink(string neu, string old, IntPtr x);
  static void Link(string from, string to) { Directory.CreateDirectory(Path.GetDirectoryName(to)); if (File.Exists(to)) File.Delete(to); if (!CreateHardLink(to, from, IntPtr.Zero)) File.Copy(from, to, true); }
  public static string Hash(string f) { using (var s = File.OpenRead(f)) using (var h = SHA256.Create()) return BitConverter.ToString(h.ComputeHash(s)).Replace("-", "").ToLower(); }
  // A mod this player does not have: from the server, and only kept when it is exactly the file the server lists
  static bool Fetch(D server, string sha, long size, string name, string to) {
    if (!Regex.IsMatch(sha, "^[0-9a-f]{64}$")) return false;
    if (!Ours(server)) { List<D> known; try { known = List(Official()["mods"]); } catch (Exception) { known = new List<D>(); } if (!known.Any(m => "" + m["sha256"] == sha && m.ContainsKey("share") && true.Equals(m["share"]))) { Log(name + " is not on the list of the main server, so it is not downloaded."); return false; } if (Fetch(main, sha, size, name, to)) return true; } // a server of somebody else can only pass on mods from the known list
    try {
      Log("Downloading mod " + name + " (" + Math.Max(1, size >> 20) + " MB)...");
      var d = Get(server, "/mod/" + sha, 20000); string got; using (var h = SHA256.Create()) got = BitConverter.ToString(h.ComputeHash(d)).Replace("-", "").ToLower();
      if (d.Length != size || got != sha) { Log("The download of " + name + " is damaged, not used."); return false; }
      Directory.CreateDirectory(Path.GetDirectoryName(to)); File.WriteAllBytes(to + ".new", d); if (File.Exists(to)) File.Delete(to); File.Move(to + ".new", to); return true;
    } catch (Exception e) { Log("Could not download " + name + ": " + e.Message); return false; }
  }
  static string Copy(string game, string folder) { var d = Path.GetPathRoot(Data).ToLower() == Path.GetPathRoot(game).ToLower() ? Data : Path.Combine(Path.GetPathRoot(game), "UnderTheSandOnline"); return Path.Combine(d, folder); }

  // A second look of the installed game: the big files are only linked, the real game stays as it is
  public static string Prepare(D server, out List<string> missing) { return Prepare(server, Json(server, "/mods"), "game", out missing); }
  public static string Prepare(D list, string folder, out List<string> missing) { return Prepare(main, list, folder, out missing); }
  static string Prepare(D server, D list, string folder, out List<string> missing) {
    missing = new List<string>(); var game = Environment.GetEnvironmentVariable("UTS_GAME") ?? FindGame(); if (game == null) throw new Exception("I can't find Under the Sand on this PC. Install it from Steam first (you need your own copy).");
    var to = Copy(game, folder); const string P = @"UnderTheSandREDUX\Content\Paks";
    var main = new FileInfo(Path.Combine(game, P, "UnderTheSandREDUX-WindowsNoEditor.pak"));
    if (main.Length != Convert.ToInt64(list["game"])) throw new Exception("Your game has a different version than this server. Update the game in Steam (or ask the server owner to update).");
    Unpack(); Update(server, list.ContainsKey("net") ? "" + list["net"] : "");
    Log("Preparing your online copy of the game...");
    foreach (var f in Directory.GetFiles(game, "*", SearchOption.AllDirectories)) {
      var rel = f.Substring(game.Length).TrimStart('\\'); if (rel.StartsWith(P, StringComparison.OrdinalIgnoreCase) && !rel.EndsWith("UnderTheSandREDUX-WindowsNoEditor.pak")) continue;
      if (Regex.IsMatch(rel, @"(?i)Win64\\(Mods\\|UE4SS|dwmapi\.dll)")) continue;
      var t = Path.Combine(to, rel); var a = new FileInfo(f); var b = new FileInfo(t); if (b.Exists && a.Length == b.Length && a.LastWriteTimeUtc == b.LastWriteTimeUtc) continue; Link(f, t); }
    var paks = Path.Combine(to, P); var want = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { main.Name };
    var have = Directory.GetFiles(Path.Combine(game, P), "*.pak").Where(f => Path.GetFileName(f) != main.Name).ToList(); var hashes = new Dictionary<string, string>();
    foreach (D m in ((System.Collections.IEnumerable)list["mods"]).Cast<D>()) {
      var name = Path.GetFileName("" + m["file"]); if (!Regex.IsMatch(name, @"^[\w .\-]+\.pak$")) continue; want.Add(name); var size = Convert.ToInt64(m["size"]);
      var t = Path.Combine(paks, name); if (File.Exists(t) && new FileInfo(t).Length == size && Hash(t) == "" + m["sha256"]) continue;
      string hit = null; foreach (var f in have) if (new FileInfo(f).Length == size) { if (!hashes.ContainsKey(f)) hashes[f] = Hash(f); if (hashes[f] == "" + m["sha256"]) { hit = f; break; } }
      if (hit != null) Link(hit, t); else if (!(m.ContainsKey("share") && true.Equals(m["share"]) && Fetch(server, "" + m["sha256"], size, name, t))) missing.Add(name + (m.ContainsKey("page") ? "   " + m["page"] : "")); }
    foreach (var f in Directory.GetFiles(paks)) if (!want.Contains(Path.GetFileName(f))) File.Delete(f); // only links in our own copy
    var win = Path.Combine(to, @"UnderTheSandREDUX\Binaries\Win64"); var mod = Mod;
    foreach (var f in Directory.GetFiles(mod, "*", SearchOption.AllDirectories)) { var t = Path.Combine(win, f.Substring(mod.Length).TrimStart('\\')); Directory.CreateDirectory(Path.GetDirectoryName(t)); if (!File.Exists(t) || !File.ReadAllBytes(t).SequenceEqual(File.ReadAllBytes(f))) { if (File.Exists(t)) File.Delete(t); File.Copy(f, t); } }
    File.Delete(Path.Combine(win, "steam_appid.txt")); // the server runs with Steam off and sends a player with Steam on back to the menu
    return win;
  }

  // ---- playing
  public static void Play(D server, string win) {
    SignIn(server); if (!new DirectoryInfo(win).Exists) throw new Exception("The game copy is gone. Press Play again.");
    var user = Path.Combine(Data, "user"); var saves = Path.Combine(user, @"Saved\SaveGames"); var hands = Path.Combine(Data, "hands"); Directory.CreateDirectory(saves); Directory.CreateDirectory(hands);
    foreach (var f in Directory.GetFiles(hands)) File.Delete(f);
    Log("Getting the newest world..."); World(server, saves);
    var own = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"UnderTheSandREDUX\Saved\SaveGames"); // the character of your own game
    if (Directory.Exists(own)) { var n = new DirectoryInfo(own).GetFiles("UTSR_SaveSlot_*.sav").OrderByDescending(f => f.LastWriteTimeUtc).FirstOrDefault(); if (n != null) n.CopyTo(Path.Combine(saves, "MyCharacter.sav"), true); var st = Path.Combine(own, "UTSR_Settings.sav"); if (File.Exists(st) && !File.Exists(Path.Combine(saves, "UTSR_Settings.sav"))) File.Copy(st, Path.Combine(saves, "UTSR_Settings.sav")); }
    using (var hole = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0))) using (var line = new Line(server)) {
      var i = new ProcessStartInfo(Path.Combine(win, "UnderTheSandREDUX-Win64-Shipping.exe"), "\"-userdir=" + user + "\" -nosteam -unattended " + Environment.GetEnvironmentVariable("UTS_EXTRA")) { UseShellExecute = false, WorkingDirectory = win };
      var e = i.EnvironmentVariables; e.Remove("SteamAppId"); e.Remove("SteamGameId"); e["UTSNET_ROLE"] = "join"; e["UTSNET_ADDR"] = "127.0.0.1:" + line.Port; e["UTSNET_WAIT"] = "127.0.0.1:" + ((IPEndPoint)hole.Client.LocalEndPoint).Port; e["UTSNET_NAME"] = "" + Cfg["name"]; e["UTSNET_ACCOUNT"] = Account(server); e["UTSNET_SLOT"] = "UTSR_SaveSlot_1"; e["UTSNET_HANDS"] = hands.Replace('\\', '/'); e["UTSNET_LOG"] = Path.Combine(Data, "game.log");
      for (int go = 1; ; go++) { var born = DateTime.UtcNow; using (var p = Process.Start(i)) { int id = p.Id; new Thread(() => StartGuard.Run(id)) { IsBackground = true }.Start(); if (go == 1) Log("Playing on " + server["name"] + ". Have fun!");
        var need = Path.Combine(hands, "need.txt");
        while (!p.WaitForExit(400)) if (File.Exists(need)) try { var at = File.GetLastWriteTimeUtc(need); if ((DateTime.UtcNow - at).TotalSeconds < 4) continue; World(server, saves); File.Delete(need); File.WriteAllText(Path.Combine(hands, "fresh.txt"), ""); Log("The next region is here."); } catch (Exception) { Thread.Sleep(600); }
        if (p.ExitCode == 0 || go >= 6 || (DateTime.UtcNow - born).TotalSeconds > 30) { Log("Game closed."); break; } Log("The game stopped while it was starting. Trying again..."); } Thread.Sleep(1500); } }
  }
  static void World(D server, string saves) { byte[] d = null; // a server that is just starting (or between regions) has no world for a moment
    for (int n = 0; d == null; n++) try { d = Get(server, "/world", 15000); } catch (WebException e) { var a = e.Response as HttpWebResponse; if (a == null || (int)a.StatusCode != 503) throw; if (n >= 45) throw new Exception("The server is not ready yet. Try again in a minute."); if (n == 0) Log("The server is starting, waiting for it..."); Thread.Sleep(2000); }
    if (d.Length < 1000 || Encoding.ASCII.GetString(d, 0, 4) != "GVAS") throw new Exception("The server sent no world."); var t = Path.Combine(saves, "UTSR_SaveSlot_1.sav"); File.WriteAllBytes(t + ".new", d); if (File.Exists(t)) File.Delete(t); File.Move(t + ".new", t); }
}

// The game talks UDP to a port of this PC, the packets go through a web socket to the server. A new game connection gets a new line
class Line : IDisposable {
  readonly UdpClient udp; readonly D server; readonly CancellationTokenSource stop = new CancellationTokenSource(); IPEndPoint game; ClientWebSocket ws; readonly Queue<byte[]> queue = new Queue<byte[]>(); readonly SemaphoreSlim more = new SemaphoreSlim(0);
  public int Port { get { return ((IPEndPoint)udp.Client.LocalEndPoint).Port; } }
  public Line(D s) { server = s; udp = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0)); udp.Client.IOControl(-1744830452, new byte[] { 0, 0, 0, 0 }, null); Task.Run((Func<Task>)Listen); }
  async Task Listen() { while (!stop.IsCancellationRequested) { try { var r = await udp.ReceiveAsync(); if (!IPAddress.IsLoopback(r.RemoteEndPoint.Address)) continue;
      if (ws == null || !r.RemoteEndPoint.Equals(game)) { game = r.RemoteEndPoint; var old = ws; if (old != null) old.Abort(); lock (queue) queue.Clear(); var n = new ClientWebSocket(); n.Options.Proxy = null; n.Options.KeepAliveInterval = TimeSpan.FromSeconds(15); n.Options.SetRequestHeader("x-account", Core.Account(server)); if (server.ContainsKey("key") && "" + server["key"] != "") n.Options.SetRequestHeader("x-key", "" + server["key"]); ws = n; var g = game; var t = Task.Run(() => Carry(n, g)); }
      lock (queue) { if (queue.Count < 400) { queue.Enqueue(r.Buffer); more.Release(); } } } catch (ObjectDisposedException) { return; } catch (Exception) { } } }
  int bad; // refused lines in a row: ask less and less often, the game itself sends many packets a second
  async Task Carry(ClientWebSocket w, IPEndPoint g) { bool up = false; try {
      await w.ConnectAsync(new Uri(Regex.Replace((string)server["address"], "^http", "ws") + "/play"), stop.Token); up = true; bad = 0;
      var back = Task.Run(async () => { var b = new byte[8192]; try { while (w.State == WebSocketState.Open) { int n = 0; WebSocketReceiveResult r; do { r = await w.ReceiveAsync(new ArraySegment<byte>(b, n, b.Length - n), stop.Token); n += r.Count; } while (!r.EndOfMessage); if (r.MessageType == WebSocketMessageType.Close) break; if (n > 0) await udp.SendAsync(b, n, g); } } catch (Exception) { } });
      while (w.State == WebSocketState.Open && ws == w) { if (!await more.WaitAsync(500)) continue; byte[] m = null; lock (queue) if (queue.Count > 0) m = queue.Dequeue(); if (m != null) await w.SendAsync(new ArraySegment<byte>(m), WebSocketMessageType.Binary, true, stop.Token); }
    } catch (Exception e) { if (ws == w && !stop.IsCancellationRequested) Core.Log("Line: " + e.Message); } if (!up) try { await Task.Delay(Math.Min(8000, 500 << Math.Min(bad++, 4)), stop.Token); } catch (Exception) { } try { } finally { if (ws == w) ws = null; w.Dispose(); } }
  public void Dispose() { stop.Cancel(); udp.Close(); if (ws != null) ws.Abort(); }
}

partial class Window : Form {
  readonly ListView list = new ListView { View = View.Details, FullRowSelect = true, MultiSelect = false, HideSelection = false, BorderStyle = BorderStyle.None, Dock = DockStyle.Fill }; readonly ListBox friends = new ListBox { BorderStyle = BorderStyle.None, Dock = DockStyle.Fill, IntegralHeight = false };
  readonly TextBox name = new TextBox { Width = 180, MaxLength = 20 }; readonly Label state = new Label { Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleLeft, AutoEllipsis = true }; readonly Button play; readonly Dictionary<string, D> info = new Dictionary<string, D>(); bool busy;
  static readonly Color Sand = Color.FromArgb(232, 190, 120), Dark = Color.FromArgb(33, 27, 24), Mid = Color.FromArgb(48, 40, 35), Light = Color.FromArgb(245, 235, 220);
  Button B(string t, EventHandler h, bool big = false) { var b = new Button { Text = t, AutoSize = true, FlatStyle = FlatStyle.Flat, ForeColor = big ? Dark : Light, BackColor = big ? Sand : Mid, Margin = new Padding(0, 0, 8, 0), Padding = new Padding(big ? 18 : 6, 3, big ? 18 : 6, 3) }; b.FlatAppearance.BorderColor = Sand; b.Click += h; return b; }
  public Window() {
    Text = "Under the Sand Online"; Font = new Font("Segoe UI", 10); BackColor = Dark; ForeColor = Light; ClientSize = new Size(860, 480); MinimumSize = new Size(760, 400); StartPosition = FormStartPosition.CenterScreen; AutoScaleMode = AutoScaleMode.Dpi;
    foreach (Control c in new Control[] { list, friends, name }) { c.BackColor = Mid; c.ForeColor = Light; }
    list.Columns.Add("Server", 250); list.Columns.Add("Players", 80); list.Columns.Add("Who is on", 250);
    var g = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(16), ColumnCount = 2, RowCount = 4 }; g.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 72)); g.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 28)); g.RowStyles.Add(new RowStyle(SizeType.AutoSize)); g.RowStyles.Add(new RowStyle(SizeType.Percent, 100)); g.RowStyles.Add(new RowStyle(SizeType.AutoSize)); g.RowStyles.Add(new RowStyle(SizeType.Absolute, 34));
    var top = new FlowLayoutPanel { AutoSize = true, Dock = DockStyle.Fill, Margin = new Padding(0, 0, 0, 10) }; top.Controls.Add(new Label { Text = "Your name", AutoSize = true, Margin = new Padding(0, 6, 8, 0) }); top.Controls.Add(name); g.Controls.Add(top, 0, 0); g.Controls.Add(new Label { Text = "Friends", AutoSize = true, Anchor = AnchorStyles.Bottom | AnchorStyles.Left, ForeColor = Sand, Margin = new Padding(12, 0, 0, 10) }, 1, 0);
    g.Controls.Add(list, 0, 1); friends.Margin = new Padding(12, 0, 0, 0); g.Controls.Add(friends, 1, 1);
    var left = new FlowLayoutPanel { AutoSize = true, Margin = new Padding(0, 12, 0, 4) }; play = B("Play", (s, e) => Start(), true); left.Controls.Add(play); left.Controls.Add(B("Add server", (s, e) => AddServer())); left.Controls.Add(B("Host a server", (s, e) => OpenHost())); left.Controls.Add(B("Remove", (s, e) => { var x = Picked(); if (x == null) return; Core.Cfg["servers"] = Core.Servers().Where(o => Core.Id(o) != Core.Id(x)).ToArray(); Core.Store(); Fill(); })); left.Controls.Add(B("My account", (s, e) => MyAccount())); g.Controls.Add(left, 0, 2);
    var right = new FlowLayoutPanel { AutoSize = true, Margin = new Padding(12, 12, 0, 4) }; right.Controls.Add(B("Add friend", (s, e) => { var n = Ask("Name your friend uses in the game:", ""); if (n != "") { Core.Cfg["friends"] = Core.Friends().Union(new[] { n }).ToArray(); Core.Store(); Fill(); } })); right.Controls.Add(B("Remove", (s, e) => { if (friends.SelectedIndex < 0) return; var n = Core.Friends()[friends.SelectedIndex]; Core.Cfg["friends"] = Core.Friends().Where(o => o != n).ToArray(); Core.Store(); Fill(); })); g.Controls.Add(right, 1, 2);
    g.Controls.Add(state, 0, 3); g.SetColumnSpan(state, 2); Controls.Add(g); AcceptButton = play; list.DoubleClick += (s, e) => Start();
    name.Text = "" + Core.Cfg["name"]; Core.Say = s => { if (IsHandleCreated) BeginInvoke((Action)(() => state.Text = s)); }; Fill(); if (list.Items.Count > 0) list.Items[0].Selected = true; var t = new System.Windows.Forms.Timer { Interval = 10000 }; t.Tick += (s, e) => Look(); t.Start(); Shown += (s, e) => { state.Text = "Pick a server and press Play."; Look(); };
  }
  D Picked() { return list.SelectedItems.Count == 0 ? null : (D)list.SelectedItems[0].Tag; }
  static string[] Who(D i) { return i != null && i.ContainsKey("players") ? ((System.Collections.IEnumerable)i["players"]).Cast<object>().Select(o => "" + o).ToArray() : new string[0]; }
  void Fill() {
    var sel = Picked(); list.BeginUpdate(); list.Items.Clear();
    foreach (var s in Core.Servers()) { D i; info.TryGetValue(Core.Id(s), out i); var it = new ListViewItem(new[] { "" + s["name"], i == null ? "offline" : true.Equals(i["ready"]) ? Who(i).Length + " / " + i["max"] : "starting", string.Join(", ", Who(i)) }) { Tag = s }; list.Items.Add(it); if (sel != null && Core.Id(sel) == Core.Id(s)) it.Selected = true; }
    list.EndUpdate(); int k = friends.SelectedIndex; friends.Items.Clear(); foreach (var f in Core.Friends()) { var on = Core.Servers().FirstOrDefault(s => { D i; return info.TryGetValue(Core.Id(s), out i) && Who(i).Contains(f, StringComparer.OrdinalIgnoreCase); }); friends.Items.Add(on == null ? f + "  (offline)" : "● " + f + "  on " + on["name"]); } if (k < friends.Items.Count) friends.SelectedIndex = k;
  }
  void Look() { foreach (var s in Core.Servers()) { var x = s; Task.Run(() => { D i = null; try { i = Core.Info(x); } catch (Exception) { } try { BeginInvoke((Action)(() => { if (i == null) info.Remove(Core.Id(x)); else { info[Core.Id(x)] = i; if (Core.CodeOf(x) != "" && "" + i["name"] != "") x["name"] = Clean("" + i["name"]); } Fill(); })); } catch (InvalidOperationException) { } }); } }
  static string Clean(string t) { t = Regex.Replace(t, @"[\p{C}]", "").Trim(); return t.Length > 40 ? t.Substring(0, 40) : t; }
  async void AddServer() { var a = Ask("Code of your friend's server (like AB3CD-EF4GH),\nor the address of a server:", ""); if (a == "") return; var c = Core.AsCode(a); D s;
    if (c != "") { s = new D { { "name", c }, { "address", "" }, { "code", c }, { "key", "" } }; state.Text = "Looking for the server..."; D i = null; await Task.Run(() => { try { i = Core.Info(s); } catch (Exception) { } }); if (i == null) state.Text = "That server is off right now, or the code is not right. It is in your list, so you can try later."; else { s["name"] = Clean("" + i["name"]); state.Text = "Found " + s["name"] + "."; if (true.Equals(i["locked"])) s["key"] = Ask("Password of the server:", ""); } }
    else { if (!Regex.IsMatch(a, "^https?://")) a = "https://" + a; Uri u; if (!Uri.TryCreate(a, UriKind.Absolute, out u) || !u.Host.Contains(".") && u.Host != "localhost") { state.Text = "That is not a code or an address."; return; } var k = Ask("Password of the server (leave empty if it has none):", ""); s = new D { { "name", u.Host }, { "address", a.TrimEnd('/') }, { "key", k } }; await Task.Run(() => { try { s["name"] = Clean("" + Core.Json(s, "/info")["name"]); } catch (Exception) { } }); }
    Core.Cfg["servers"] = Core.Servers().Where(o => Core.Id(o) != Core.Id(s)).Concat(new[] { s }).ToArray(); Core.Store(); Fill(); Look(); }
  void MyAccount() {
    var old = "" + Core.Cfg["account"]; var c = Ask("Your account code. Save it to get your account back on\nanother PC: paste it here there. Never show it to anybody.", old).ToLower(); if (c == "" || c == old) return;
    if (!Core.IsCode(c)) { state.Text = "That is not an account code. Nothing changed."; return; }
    if (MessageBox.Show(this, "Switch this launcher to the other account? The account that is on it now can only come back with its own code.", Text, MessageBoxButtons.YesNo) != DialogResult.Yes) return;
    Core.Cfg["account"] = c; Core.Store(); state.Text = "This launcher now uses the other account.";
  }
  string Ask(string q, string v) { using (var f = new Form { Text = Text, Font = Font, ClientSize = new Size(440, 142), FormBorderStyle = FormBorderStyle.FixedDialog, StartPosition = FormStartPosition.CenterParent, MaximizeBox = false, MinimizeBox = false, BackColor = Dark, ForeColor = Light }) { var t = new TextBox { Text = v, Location = new Point(16, 60), Width = 408, BackColor = Mid, ForeColor = Light }; var b = B("OK", null); b.DialogResult = DialogResult.OK; b.Location = new Point(350, 98); f.Controls.Add(new Label { Text = q, AutoSize = true, Location = new Point(16, 14) }); f.Controls.Add(t); f.Controls.Add(b); f.AcceptButton = b; return f.ShowDialog(this) == DialogResult.OK ? t.Text.Trim() : ""; } }
  async void Start() {
    if (busy) return; var s = Picked(); var n = Regex.Replace(name.Text, @"[^\w \-]", "").Trim(); if (s == null) { state.Text = "Pick a server first."; return; } if (n == "") { state.Text = "Type your name first."; name.Focus(); return; }
    Core.Cfg["name"] = n; name.Text = n; Core.Store(); busy = true; play.Enabled = false;
    try { List<string> miss = null; string win = await Task.Run(() => { try { Core.Info(s); } catch (Exception) { throw new Exception("The server \"" + s["name"] + "\" is off right now."); } return Core.Prepare(s, out miss); });
      if (miss.Count > 0) MessageBox.Show(this, "This server uses mods you don't have yet. Install these the normal way from their makers' pages, then press Play again:\n\n" + string.Join("\n", miss), Text);
      else await Task.Run(() => Core.Play(s, win)); }
    catch (Exception e) { Core.Log("Problem: " + e.Message); }
    busy = false; play.Enabled = true; Look();
  }
}
static class Program {
  [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
  [STAThread] static int Main(string[] a) {
    ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072; ServicePointManager.UseNagleAlgorithm = false; ServicePointManager.DefaultConnectionLimit = 50; Core.Load();
    if (a.Length > 0 && a[0] == "--play") { try { Core.Cfg["name"] = a[2]; var s = new D { { "name", "test" }, { "address", Core.AsCode(a[1]) == "" ? a[1] : "" }, { "code", Core.AsCode(a[1]) }, { "key", a.Length > 3 ? a[3] : "" } }; Core.Info(s); List<string> miss; var w = Core.Prepare(s, out miss); if (miss.Count > 0) { Core.Log("missing: " + string.Join(", ", miss)); return 2; } Core.Play(s, w); return 0; } catch (Exception e) { Core.Log("Problem: " + e.Message); return 1; } }
    if (a.Length > 0 && a[0] == "--host") { try { Host.Start(); var end = Path.Combine(Host.Dir, "stop.txt"); File.Delete(end); File.WriteAllText(Path.Combine(Host.Dir, "code.txt"), Host.Code); while (!File.Exists(end)) Thread.Sleep(300); Host.Stop(); return 0; } catch (Exception e) { Core.Log("Problem: " + e); return 1; } }
    SetProcessDPIAware(); Application.EnableVisualStyles(); var f = new Window();
    if (a.Length > 1 && a[0] == "--picture") { f.StartPosition = FormStartPosition.Manual; f.Location = new Point(-4000, -4000); f.ShowInTaskbar = false; f.Show(); Form t = f; if (a.Length > 2) { f.OpenHost(); t = Application.OpenForms[Application.OpenForms.Count - 1]; } for (int i = 0; i < 60; i++) { Application.DoEvents(); Thread.Sleep(50); } using (var b = new Bitmap(t.Width, t.Height)) { t.DrawToBitmap(b, new Rectangle(0, 0, t.Width, t.Height)); b.Save(a[1]); } return 0; }
    Application.Run(f); return 0; }
}
