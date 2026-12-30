// "Host a server": the launcher runs the game a second time without a picture, opens a free Cloudflare tunnel to it and gives out a short code.
// Nothing is opened on the router, and both the game server and the front door only listen on this PC itself.
using System; using System.Collections.Generic; using System.Diagnostics; using System.Drawing; using System.IO; using System.Linq; using System.Net; using System.Net.Sockets; using System.Net.WebSockets;
using System.Runtime.InteropServices; using System.Security.Cryptography; using System.Text; using System.Text.RegularExpressions; using System.Threading; using System.Threading.Tasks; using System.Windows.Forms;
using D = System.Collections.Generic.Dictionary<string, object>;

static class Host {
  // Cloudflare's own program for the tunnel, from Cloudflare's own release page. Only this exact file is ever started
  const string TunnelUrl = "https://github.com/cloudflare/cloudflared/releases/download/2026.12.2/cloudflared-windows-amd64.exe", TunnelSha = "6957105acaf646bd45a85f651057bde93738a7124dc41d6324f8abfe530a7264"; const long TunnelSize = 56006800;
  public static readonly string Dir = Path.Combine(Core.Data, "server"); static readonly string Hands = Path.Combine(Dir, "hands"), Players = Path.Combine(Dir, "players"), User = Path.Combine(Dir, "user"), Slot = Path.Combine(User, @"Saved\SaveGames\UTSR_SaveSlot_1.sav"), Files = Path.Combine(Dir, "tunnel");
  public static bool Running { get; private set; } public static string State = "Not running", Url = ""; public static int Port; static int game; static Process server, tunnel; static CancellationTokenSource stop; static D mods; static string paks; static HttpListener door; static Task[] work = new Task[0];
  static readonly object gate = new object(); static D accounts = new D(); static List<D> bans = new List<D>(); static readonly HashSet<Visitor> lines = new HashSet<Visitor>(); static readonly Dictionary<string, HashSet<string>> seen = new Dictionary<string, HashSet<string>>(); static readonly Dictionary<string, int> fresh = new Dictionary<string, int>();
  class Visitor { public string Me, Ip; public CancellationTokenSource Off = new CancellationTokenSource(); }

  public static D Cfg { get { if (!Core.Cfg.ContainsKey("host") || !(Core.Cfg["host"] is D)) { var k = new byte[16]; using (var g = new RNGCryptoServiceProvider()) g.GetBytes(k); Core.Cfg["host"] = new D { { "secret", BitConverter.ToString(k).Replace("-", "").ToLower() }, { "name", "" }, { "password", "" }, { "max", 8 } }; Core.Store(); } return (D)Core.Cfg["host"]; } }
  static string Sha(string s) { using (var h = SHA256.Create()) return BitConverter.ToString(h.ComputeHash(Encoding.UTF8.GetBytes(s))).Replace("-", "").ToLower(); }
  // The code friends type in. It is made from a secret that stays on this PC, so nobody else can take it over
  public static string Code { get { return CodeOf("" + Cfg["secret"]); } }
  public static string CodeOf(string secret) { const string abc = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"; byte[] h; using (var s = SHA256.Create()) h = s.ComputeHash(Encoding.UTF8.GetBytes("uts-host|" + secret)); var o = ""; for (int i = 0; i < 10; i++) o += abc[h[i] % 31]; return o.Substring(0, 5) + "-" + o.Substring(5); }
  public static bool HasWorld { get { return File.Exists(Slot); } }

  // ---- everything the server starts also ends with the launcher, even when that is closed the hard way
  [StructLayout(LayoutKind.Sequential)] struct Limits { public long a, b; public uint Flags; public UIntPtr c, d; public uint e; public UIntPtr f; public uint g, h; public ulong i, j, k, l, m, n; public UIntPtr o, p, q, r; }
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr a, string n); [DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr j, int c, ref Limits l, int n); [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr j, IntPtr p);
  [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint f); static IntPtr job;
  static void Tie(Process p) { if (job == IntPtr.Zero) { job = CreateJobObject(IntPtr.Zero, null); var l = new Limits { Flags = 0x2000 }; SetInformationJobObject(job, 9, ref l, Marshal.SizeOf(typeof(Limits))); } AssignProcessToJobObject(job, p.Handle); }
  static int Free(bool udp) { using (var s = new Socket(AddressFamily.InterNetwork, udp ? SocketType.Dgram : SocketType.Stream, udp ? ProtocolType.Udp : ProtocolType.Tcp)) { s.Bind(new IPEndPoint(IPAddress.Loopback, 0)); return ((IPEndPoint)s.LocalEndPoint).Port; } }
  static void Tell(string s) { State = s; Core.Log("Server: " + s); }
  static void Kill(Process p) { try { if (p != null && !p.HasExited) { p.Kill(); p.WaitForExit(8000); } } catch (Exception) { } }

  // ---- worlds. The saves of the own game are only read, never changed; a world that is replaced is kept
  public static void NewWorld(string from) { Directory.CreateDirectory(Path.GetDirectoryName(Slot)); byte[] d = from == null ? Core.Inside("newworld.sav") : File.ReadAllBytes(from); if (d == null || d.Length < 1000 || Encoding.ASCII.GetString(d, 0, 4) != "GVAS") throw new Exception("That is not a world of Under the Sand.");
    if (File.Exists(Slot)) { var old = Path.Combine(Dir, "old worlds"); Directory.CreateDirectory(old); var at = Path.Combine(old, DateTime.Now.ToString("yyyy-MM-dd HH-mm-ss")); Directory.CreateDirectory(at); File.Copy(Slot, Path.Combine(at, "UTSR_SaveSlot_1.sav")); if (Directory.Exists(Players)) { Directory.CreateDirectory(Path.Combine(at, "players")); foreach (var f in Directory.GetFiles(Players)) { File.Copy(f, Path.Combine(at, "players", Path.GetFileName(f))); File.Delete(f); } } }
    File.WriteAllBytes(Slot, d); }

  static D Read(string f) { try { return Core.Parse(File.ReadAllText(f)); } catch (Exception) { return null; } }
  static void Write(string f, object o) { File.WriteAllText(f + ".new", Core.Text(o)); if (File.Exists(f)) File.Delete(f); File.Move(f + ".new", f); }
  static readonly string AccFile = Path.Combine(Dir, "accounts.json"), BanFile = Path.Combine(Dir, "bans.json");

  public static void Start() {
    if (Running) return; foreach (var d in new[] { Dir, Hands, Players, Files }) Directory.CreateDirectory(d);
    try { hold = new FileStream(Path.Combine(Dir, "in use"), FileMode.Create, FileAccess.Write, FileShare.None, 1, FileOptions.DeleteOnClose); } catch (IOException) { throw new Exception("Your server is running already, from another launcher window."); }
    try { Begin(); } catch (Exception) { hold.Dispose(); throw; }
  }
  static FileStream hold;
  static void Begin() { if (!HasWorld) NewWorld(null);
    accounts = Read(AccFile) ?? new D(); var b = Read(BanFile); bans = b != null && b.ContainsKey("bans") ? Core.List(b["bans"]) : new List<D>(); foreach (var f in Directory.GetFiles(Hands)) File.Delete(f);
    Tell("Getting ready..."); mods = Core.Official(); string win; List<string> miss; win = Core.Prepare(mods, "server-game", out miss); if (miss.Count > 0) throw new Exception("These mods could not be downloaded: " + string.Join(", ", miss)); paks = Path.GetFullPath(Path.Combine(win, @"..\..\Content\Paks"));
    game = Free(true); stop = new CancellationTokenSource(); Url = ""; Door(); Running = true; var t = stop.Token;
    work = new[] { Task.Factory.StartNew(() => Safe(() => RunGame(win, t), t), TaskCreationOptions.LongRunning), Task.Factory.StartNew(() => Safe(() => RunTunnel(t), t), TaskCreationOptions.LongRunning), Task.Factory.StartNew(() => Safe(() => Announce(t), t), TaskCreationOptions.LongRunning), Task.Run(() => MainLine(t)) };
  }
  static void Safe(Action a, CancellationToken t) { while (!t.IsCancellationRequested) { try { a(); } catch (Exception e) { if (!t.IsCancellationRequested) Core.Log("Server problem, going on: " + e.Message); } t.WaitHandle.WaitOne(3000); } }
  public static void Stop() {
    if (!Running) return; Tell("Saving the world..."); try { if (Ready(Status()) && File.Exists(Slot)) { var was = File.GetLastWriteTimeUtc(Slot); File.WriteAllText(Path.Combine(Hands, "save.txt"), ""); for (int i = 0; i < 60 && File.GetLastWriteTimeUtc(Slot) == was; i++) Thread.Sleep(250); Thread.Sleep(1500); } } catch (Exception) { }
    stop.Cancel(); Forget(); lock (gate) foreach (var l in lines) l.Off.Cancel(); try { door.Close(); } catch (Exception) { } Kill(tunnel); Kill(server); Task.WaitAll(work, 10000); SetThreadExecutionState(0x80000000); Running = false; Url = ""; hold.Dispose(); Tell("Not running");
  }

  // ---- the game without a picture. Started again when it ends or hangs
  static void RunGame(string win, CancellationToken t) {
    var i = new ProcessStartInfo(Path.Combine(win, "UnderTheSandREDUX-Win64-Shipping.exe"), "\"-userdir=" + User + "\" -nullrhi -nosound -unattended -nosplash -nosteam -multihome=127.0.0.1 -port=" + game) { UseShellExecute = false, WorkingDirectory = win, CreateNoWindow = true };
    var e = i.EnvironmentVariables; foreach (var k in e.Keys.Cast<string>().Where(k => k.ToUpper().StartsWith("UTS") || k.ToLower().StartsWith("steam")).ToList()) e.Remove(k);
    e["UTSNET_ROLE"] = "server"; e["UTSNET_NAME"] = "Server"; e["UTSNET_SLOT"] = "UTSR_SaveSlot_1"; e["UTSNET_LOG"] = Path.Combine(Dir, "server.log"); e["UTSNET_HANDS"] = Hands.Replace('\\', '/'); e["UTSNET_PLAYERS"] = Players.Replace('\\', '/'); e["UTSNET_MAX_PLAYERS"] = "" + Max;
    var born = DateTime.UtcNow; Tell("The world is loading (about a minute)..."); File.Delete(Path.Combine(Hands, "status.json"));
    using (var p = Process.Start(i)) { server = p; Tie(p); int id = p.Id; new Thread(() => StartGuard.Run(id)) { IsBackground = true }.Start(); try { p.PriorityClass = ProcessPriorityClass.AboveNormal; } catch (Exception) { }
      var good = DateTime.UtcNow; bool up = false; while (!p.WaitForExit(1000)) { SetThreadExecutionState(0x80000001); if (t.IsCancellationRequested) { Kill(p); return; } if (Ready(Status())) { good = DateTime.UtcNow; if (!up) { up = true; Tell("Running"); } } else if (up && (DateTime.UtcNow - good).TotalSeconds > 25) { up = false; Tell("The world is loading..."); } if ((DateTime.UtcNow - good).TotalSeconds > 240) { Core.Log("The server hangs, starting it again."); Kill(p); } }
      if (!t.IsCancellationRequested) Tell("The server stopped (code " + p.ExitCode + ") after " + (int)(DateTime.UtcNow - born).TotalSeconds + " s. Starting it again..."); }
  }
  public static int Max { get { int n; return int.TryParse("" + Cfg["max"], out n) ? Math.Max(1, Math.Min(16, n)) : 8; } }
  static D Status() { return Read(Path.Combine(Hands, "status.json")) ?? new D(); }
  static bool Ready(D s) { return s.ContainsKey("ready") && true.Equals(s["ready"]) && s.ContainsKey("at") && Math.Abs((DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds - Convert.ToDouble(s["at"])) < 20; }
  public static string[] Online() { var s = Status(); return Running && Ready(s) && s.ContainsKey("players") ? ((System.Collections.IEnumerable)s["players"]).Cast<object>().Select(o => "" + o).ToArray() : new string[0]; }

  // ---- the way in from outside
  static void GetTunnel() {
    var f = Path.Combine(Files, "cloudflared.exe"); if (File.Exists(f) && new FileInfo(f).Length == TunnelSize && Core.Hash(f) == TunnelSha) return;
    Core.Log("Downloading Cloudflare's tunnel program (53 MB, only the first time)..."); var r = (HttpWebRequest)WebRequest.Create(TunnelUrl); r.UserAgent = "UnderTheSandOnline"; r.Timeout = 20000; r.ReadWriteTimeout = 30000;
    using (var a = r.GetResponse()) using (var i = a.GetResponseStream()) using (var o = File.Create(f + ".new")) { var b = new byte[65536]; int n; long all = 0; while ((n = i.Read(b, 0, b.Length)) > 0) { o.Write(b, 0, n); all += n; if (all > TunnelSize) break; } }
    if (new FileInfo(f + ".new").Length != TunnelSize || Core.Hash(f + ".new") != TunnelSha) { File.Delete(f + ".new"); throw new Exception("The tunnel program did not arrive in one piece. Try again."); } if (File.Exists(f)) File.Delete(f); File.Move(f + ".new", f);
  }
  static void RunTunnel(CancellationToken t) { GetTunnel();
    var none = Path.Combine(Files, "empty.yml"); File.WriteAllText(none, ""); // not the settings of a tunnel this PC may have already
    var i = new ProcessStartInfo(Path.Combine(Files, "cloudflared.exe"), "tunnel --config \"" + none + "\" --no-autoupdate --http-host-header 127.0.0.1:" + Port + " --url http://127.0.0.1:" + Port) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardError = true, WorkingDirectory = Files };
    foreach (var k in i.EnvironmentVariables.Keys.Cast<string>().Where(k => k.ToUpper().StartsWith("TUNNEL_")).ToList()) i.EnvironmentVariables.Remove(k);
    using (var p = Process.Start(i)) { tunnel = p; Tie(p); string found = null, l; if (t.IsCancellationRequested) { Kill(p); return; }
      while ((l = p.StandardError.ReadLine()) != null) { var m = Regex.Match(l, @"https://(?!api\.)[a-z0-9\-]+\.trycloudflare\.com"); if (m.Success) found = m.Value; if (found != null && l.Contains("Registered tunnel connection") && Url != found) { Url = found; Core.Log("Server: the tunnel is open, waiting for Cloudflare to make its name known"); told = DateTime.MinValue; } if (l.Contains(" ERR ")) Core.Log("Tunnel: " + Regex.Replace(l, @"^\S+ ERR ", "")); }
      p.WaitForExit(); Url = ""; if (!t.IsCancellationRequested) Core.Log("The tunnel closed, opening a new one."); }
  }
  // The address of the tunnel is another one after each start. The main server keeps which code belongs to which address
  static DateTime told; public static string Listed = "";
  static void Announce(CancellationToken t) { int bad = 0; while (!t.IsCancellationRequested) { var u = Url; if (u == "" || Listed != u && bad > 0 && u != asked) bad = 0; if (u != "" && Known && (DateTime.UtcNow - told).TotalSeconds > (Listed == u && bad == 0 ? 60 : 4)) { told = DateTime.UtcNow; asked = u;
      if (!Reached(u)) { if (++bad == (Listed == u ? 8 : 60)) { Core.Log("The tunnel does not answer, opening a new one."); bad = 0; Listed = ""; Url = ""; Kill(tunnel); } } else { bad = 0; try { Core.Ask("/host", new Dictionary<string, string> { { "x-secret", "" + Cfg["secret"] }, { "x-url", u } }); if (Listed != u) Core.Log("Server: the own tunnel works, friends now come in directly"); Listed = u; } catch (Exception e) { Listed = ""; told = DateTime.UtcNow.AddSeconds(15); Core.Log("The code could not be registered: " + e.Message); } } }
    t.WaitHandle.WaitOne(1000); } }
  static string asked = "";
  // The line to the main server: it makes the code known, and friends come in through it as long as the own tunnel does not work yet
  public static volatile bool Known;
  static async Task<ClientWebSocket> Open(string path, CancellationToken t) { var w = new ClientWebSocket(); try { w.Options.Proxy = null; w.Options.KeepAliveInterval = TimeSpan.FromSeconds(15); w.Options.SetRequestHeader("x-secret", "" + Cfg["secret"]); w.Options.SetRequestHeader("x-port", "" + Port); using (var o = CancellationTokenSource.CreateLinkedTokenSource(t)) { o.CancelAfter(15000); await w.ConnectAsync(new Uri(Regex.Replace(Core.Main, "^http", "ws") + path), o.Token); } return w; } catch (Exception) { w.Dispose(); throw; } }
  static async Task MainLine(CancellationToken t) { var b = new byte[256]; string said = ""; while (!t.IsCancellationRequested) { try { using (var w = await Open("/line", t)) { Known = true; told = DateTime.MinValue; Listed = ""; said = ""; Core.Log("Server: friends can join with the code " + Code);
        while (true) { var r = await w.ReceiveAsync(new ArraySegment<byte>(b), t); if (r.MessageType == WebSocketMessageType.Close) break; var id = Encoding.ASCII.GetString(b, 0, r.Count); if (Regex.IsMatch(id, "^[0-9a-f]{32}$")) { var go = Task.Run(() => Visit(id, t)); } } } } catch (Exception e) { if (!t.IsCancellationRequested && e.Message != said) Core.Log("No line to the main server, trying again: " + (said = e.Message)); }
      Known = false; Listed = ""; try { await Task.Delay(5000, t); } catch (Exception) { } } Known = false; }
  static async Task Visit(string id, CancellationToken t) { using (var off = CancellationTokenSource.CreateLinkedTokenSource(t)) try { using (var c = new TcpClient { NoDelay = true }) using (var w = await Open("/line/" + id, t)) { await c.ConnectAsync(IPAddress.Loopback, Port); var s = c.GetStream(); off.Token.Register(() => { w.Abort(); c.Close(); });
        var back = Task.Run(async () => { var o = new byte[32768]; try { int n; while ((n = await s.ReadAsync(o, 0, o.Length)) > 0) await w.SendAsync(new ArraySegment<byte>(o, 0, n), WebSocketMessageType.Binary, true, off.Token); await w.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "", off.Token); await Task.Delay(3000, off.Token); } catch (Exception) { } off.Cancel(); });
        var b = new byte[32768]; while (true) { var r = await w.ReceiveAsync(new ArraySegment<byte>(b), off.Token); if (r.MessageType == WebSocketMessageType.Close) break; await s.WriteAsync(b, 0, r.Count); } off.Cancel(); await back; } } catch (Exception) { off.Cancel(); } }
  // A new tunnel takes a minute or two until Cloudflare knows its name. Asking for a name too early makes this PC remember that it does not exist,
  // so this goes to Cloudflare itself with the name inside: the whole way in from outside is tried, and the code is only given out when it works
  static bool Reached(string url) { try { var n = new Uri(url).Host; using (var c = new TcpClient()) { var a = Dns.GetHostAddresses("trycloudflare.com").First(x => x.AddressFamily == AddressFamily.InterNetwork); if (!c.ConnectAsync(a, 443).Wait(5000)) return false; c.ReceiveTimeout = c.SendTimeout = 8000;
      using (var s = new System.Net.Security.SslStream(c.GetStream())) { s.AuthenticateAsClient(n, null, System.Security.Authentication.SslProtocols.Tls12, false); var b = Encoding.ASCII.GetBytes("GET /info HTTP/1.1\r\nHost: " + n + "\r\nUser-Agent: UnderTheSandOnline\r\nConnection: close\r\n\r\n"); s.Write(b); using (var r = new StreamReader(s)) return ("" + r.ReadLine()).Contains(" 200"); } } } catch (Exception) { return false; } }
  static void Forget() { Listed = ""; try { Core.Ask("/host", new Dictionary<string, string> { { "x-secret", "" + Cfg["secret"] }, { "x-url", "" } }); } catch (Exception) { } }

  // ---- the front door: the same questions and answers as launcher/gate.js
  static void Door() { for (int n = 0; ; n++) try { Port = Free(false); door = new HttpListener(); door.Prefixes.Add("http://127.0.0.1:" + Port + "/"); door.IgnoreWriteExceptions = true; door.Start(); break; } catch (HttpListenerException) { if (n > 5) throw; }
    var d = door; Task.Run(async () => { while (d.IsListening) { HttpListenerContext c = null; try { c = await d.GetContextAsync(); } catch (Exception) { } if (c == null) { if (!d.IsListening) return; await Task.Delay(100); continue; } var x = c; var go = Task.Run(async () => { try { await Answer(x); } catch (Exception) { try { x.Response.Abort(); } catch (Exception) { } } }); } }); }
  static bool Same(string a, string b) { int d = a.Length ^ b.Length; for (int i = 0; i < a.Length && i < b.Length; i++) d |= a[i] ^ b[i]; return d == 0; }
  static void Say(HttpListenerContext c, int code, string text, string type = "text/plain") { var b = Encoding.UTF8.GetBytes(text); c.Response.StatusCode = code; c.Response.ContentType = type; c.Response.ContentLength64 = b.Length; c.Response.OutputStream.Write(b, 0, b.Length); c.Response.Close(); }
  static bool Banned(string me, string ip) { var now = DateTime.UtcNow; return bans.Any(b => (!b.ContainsKey("until") || DateTime.Parse("" + b["until"], null, System.Globalization.DateTimeStyles.RoundtripKind) > now) && ("" + b["account"] == me || ip != "" && seen.ContainsKey("" + b["account"]) && seen["" + b["account"]].Contains(ip))); }
  static void Saw(string me, string ip) { if (ip == "") return; if (seen.Count > 5000) seen.Clear(); if (!seen.ContainsKey(me)) seen[me] = new HashSet<string>(); if (seen[me].Count < 20) seen[me].Add(ip); }
  static async Task Answer(HttpListenerContext c) {
    var q = c.Request; var url = q.Url.AbsolutePath; var ip = "" + q.Headers["cf-connecting-ip"]; if (q.HttpMethod != "GET") { Say(c, 405, ""); return; } var key = "" + Cfg["password"]; var id = "" + q.Headers["x-account"];
    if (url == "/info") { var s = Status(); Say(c, 200, Core.Text(new D { { "name", Name }, { "locked", key != "" }, { "max", Max }, { "ready", Ready(s) }, { "players", Online() }, { "mods", Core.List(mods["mods"]).Count }, { "code", Code } }), "application/json"); return; }
    if (key != "" && !Same("" + q.Headers["x-key"], key)) { Say(c, 403, "wrong password"); return; }
    if (url == "/play" && q.IsWebSocketRequest) { await Carry(c, id, ip); return; }
    if (url == "/account") { Account(c, id, ip); return; }
    if (url == "/mods") { Say(c, 200, Core.Text(mods), "application/json"); return; }
    if (url.StartsWith("/mod/")) { var m = Core.List(mods["mods"]).FirstOrDefault(x => "" + x["sha256"] == url.Substring(5) && x.ContainsKey("share") && true.Equals(x["share"])); if (m == null) { Say(c, 404, ""); return; } await Send(c, Path.Combine(paks, Path.GetFileName("" + m["file"]))); return; }
    if (url == "/world") { if (!Ready(Status())) { Say(c, 503, "not ready"); return; } await Send(c, Slot); return; }
    Say(c, 404, "");
  }
  static async Task Send(HttpListenerContext c, string f) { using (var s = new FileStream(f, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) { c.Response.ContentType = "application/octet-stream"; c.Response.ContentLength64 = s.Length; await s.CopyToAsync(c.Response.OutputStream); } c.Response.Close(); }
  public static string Name { get { var n = ("" + Cfg["name"]).Trim(); return n != "" ? n : "" + Core.Cfg["name"] != "" ? Core.Cfg["name"] + "'s server" : "A player's server"; } }
  static void Account(HttpListenerContext c, string id, string ip) {
    var name = ""; try { name = Uri.UnescapeDataString("" + c.Request.Headers["x-name"]).Trim(); } catch (Exception) { } if (!Core.IsCode(id) || !Regex.IsMatch(name, @"^[\p{L}\p{N}_ \-]{1,20}$")) { Say(c, 400, "bad name"); return; }
    var me = Sha(id); int no = 0; var day = DateTime.UtcNow.ToString("yyyy-MM-dd");
    lock (gate) { D a = accounts.ContainsKey(me) ? accounts[me] as D : null; if (Banned(me, ip)) no = 403; else if (accounts.Any(x => x.Key != me && x.Value is D && string.Equals("" + ((D)x.Value)["name"], name, StringComparison.OrdinalIgnoreCase))) no = 409;
      else { if (a == null) { var k = day + " " + ip; int n; fresh.TryGetValue(k, out n); if (n >= 10) no = 429; else { if (fresh.Count > 5000) fresh.Clear(); fresh[k] = n + 1; a = new D { { "since", day }, { "name", "" } }; } }
        if (no == 0) { if ("" + a["name"] != name) { a["name"] = name; accounts[me] = a; Write(AccFile, accounts); } Saw(me, ip); } } }
    Say(c, no == 0 ? 200 : no, no == 0 ? "ok" : no == 403 ? "banned" : no == 409 ? "taken" : "too many");
  }
  public static bool Remove(string name, bool forever) { lock (gate) { var hit = accounts.FirstOrDefault(x => x.Value is D && string.Equals("" + ((D)x.Value)["name"], name, StringComparison.OrdinalIgnoreCase)); if (hit.Key == null) return false;
      bans.RemoveAll(b => "" + b["account"] == hit.Key); var n = new D { { "name", name }, { "account", hit.Key } }; if (!forever) n["until"] = DateTime.UtcNow.AddMinutes(5).ToString("o"); bans.Add(n); Write(BanFile, new D { { "bans", bans } }); foreach (var l in lines) if (Banned(l.Me, l.Ip)) l.Off.Cancel(); Core.Log("Server: " + name + (forever ? " is banned" : " is out for 5 minutes")); return true; } }
  public static string[] BannedNames() { lock (gate) return bans.Where(b => !b.ContainsKey("until")).Select(b => "" + b["name"]).ToArray(); }
  public static void Unban() { lock (gate) { bans.Clear(); Write(BanFile, new D { { "bans", bans } }); } }

  // One line per game connection: a web socket on one side, the game's UDP on the other
  static async Task Carry(HttpListenerContext c, string id, string ip) {
    var v = new Visitor { Me = Sha(id), Ip = ip }; lock (gate) { if (!Core.IsCode(id) || Banned(v.Me, ip) || lines.Count >= Max * 2) v.Me = null; else { lines.Add(v); Saw(v.Me, ip); } } if (v.Me == null) { Say(c, 403, ""); return; }
    WebSocket w = null; using (var udp = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0))) try {
      w = (await c.AcceptWebSocketAsync(null, 16384, TimeSpan.FromSeconds(20))).WebSocket; udp.Client.IOControl(-1744830452, new byte[] { 0, 0, 0, 0 }, null); udp.Connect(IPAddress.Loopback, game); var last = DateTime.UtcNow; var off = CancellationTokenSource.CreateLinkedTokenSource(v.Off.Token, stop.Token);
      var back = Task.Run(async () => { try { while (w.State == WebSocketState.Open) { var r = await udp.ReceiveAsync(); await w.SendAsync(new ArraySegment<byte>(r.Buffer), WebSocketMessageType.Binary, true, off.Token); } } catch (Exception) { off.Cancel(); } });
      var idle = Task.Run(async () => { try { while (true) { await Task.Delay(5000, off.Token); if ((DateTime.UtcNow - last).TotalSeconds > 60) off.Cancel(); } } catch (Exception) { } });
      var b = new byte[4097]; while (w.State == WebSocketState.Open) { int n = 0; WebSocketReceiveResult r; do { r = await w.ReceiveAsync(new ArraySegment<byte>(b, n, b.Length - n), off.Token); n += r.Count; } while (!r.EndOfMessage && n < b.Length); if (r.MessageType != WebSocketMessageType.Binary || n > 4096) break; last = DateTime.UtcNow; if (n > 0) udp.Send(b, n); }
    } catch (Exception) { } finally { v.Off.Cancel(); lock (gate) lines.Remove(v); if (w != null) { w.Abort(); w.Dispose(); } }
  }
}

partial class Window {
  Form hostForm;
  public void OpenHost() { float z; using (var q = CreateGraphics()) z = q.DpiX / 96;
    if (hostForm != null && !hostForm.IsDisposed) { hostForm.Activate(); return; }
    var f = hostForm = new Form { Text = "Host a server", Font = Font, ClientSize = new Size((int)(560 * z), (int)(560 * z)), FormBorderStyle = FormBorderStyle.FixedDialog, MinimizeBox = false, StartPosition = FormStartPosition.CenterParent, MaximizeBox = false, BackColor = Dark, ForeColor = Light, AutoScaleMode = AutoScaleMode.None, Icon = Icon };
    var g = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(16), ColumnCount = 2 }; g.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize)); g.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100)); f.Controls.Add(g); int row = 0;
    Action<Control, bool> wide = (c, grow) => { g.RowStyles.Add(grow ? new RowStyle(SizeType.Percent, 100) : new RowStyle(SizeType.AutoSize)); g.Controls.Add(c, 0, row); g.SetColumnSpan(c, 2); row++; };
    Action<string, Control> line = (t, c) => { g.RowStyles.Add(new RowStyle(SizeType.AutoSize)); g.Controls.Add(new Label { Text = t, AutoSize = true, Margin = new Padding(0, 7, 12, 4) }, 0, row); c.Margin = new Padding(0, 4, 0, 4); g.Controls.Add(c, 1, row); row++; };
    wide(new Label { Text = "Your PC runs the world, friends join with your code. Nothing to set up on your router.\nThe server is on as long as this launcher is open. It needs about 3 GB of free memory.", AutoSize = true, Margin = new Padding(0, 0, 0, 8) }, false);
    var n = new TextBox { Text = Host.Name, Width = (int)(260 * z), MaxLength = 40, BackColor = Mid, ForeColor = Light }; line("Server name", n);
    var p = new TextBox { Text = "" + Host.Cfg["password"], Width = (int)(260 * z), MaxLength = 40, BackColor = Mid, ForeColor = Light }; line("Password (may stay empty)", p);
    var m = new NumericUpDown { Minimum = 1, Maximum = 16, Value = Host.Max, Width = (int)(70 * z), BackColor = Mid, ForeColor = Light }; line("Most players", m);
    var w = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = (int)(330 * z), BackColor = Mid, ForeColor = Light, FlatStyle = FlatStyle.Flat }; var from = new List<string>();
    Action worlds = () => { w.Items.Clear(); from.Clear(); if (Host.HasWorld) { w.Items.Add("Go on with the world of my server"); from.Add("keep"); } w.Items.Add("A brand-new world"); from.Add(null); var own = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"UnderTheSandREDUX\Saved\SaveGames"); if (Directory.Exists(own)) foreach (var s in new DirectoryInfo(own).GetFiles("UTSR_SaveSlot_*.sav").OrderByDescending(x => x.LastWriteTime)) { w.Items.Add("A copy of my own save " + Regex.Match(s.Name, @"\d+").Value + " (" + s.LastWriteTime.ToString("d MMM yyyy") + ")"); from.Add(s.FullName); } w.SelectedIndex = 0; }; worlds(); line("World", w);
    var code = new Label { Text = Host.Code, AutoSize = true, Font = new Font("Consolas", 18, FontStyle.Bold), ForeColor = Sand, Margin = new Padding(0, 2, 12, 0) }; var cr = new FlowLayoutPanel { AutoSize = true, WrapContents = false }; cr.Controls.Add(code); cr.Controls.Add(B("Copy", (s, e) => { try { Clipboard.SetText(Host.Code); } catch (Exception) { } })); line("Your code", cr);
    var st = new Label { AutoSize = true, MaximumSize = new Size((int)(520 * z), 0), Margin = new Padding(0, 8, 0, 8), ForeColor = Sand }; wide(st, false);
    wide(new Label { Text = "Players on your server", AutoSize = true, Margin = new Padding(0, 4, 0, 4) }, false); var who = new ListBox { Dock = DockStyle.Fill, BackColor = Mid, ForeColor = Light, BorderStyle = BorderStyle.None, IntegralHeight = false }; wide(who, true);
    bool wait = false; Button go = null; var bar = new FlowLayoutPanel { AutoSize = true, Margin = new Padding(0, 10, 0, 0) };
    go = B("Start server", async (s, e) => { if (wait) return; wait = true; go.Enabled = false; try {
        if (Host.Running) { if (Host.Online().Length == 0 || MessageBox.Show(f, "Players are on your server. Stop it anyway?", f.Text, MessageBoxButtons.YesNo) == DialogResult.Yes) await Task.Run(() => Host.Stop()); }
        else { var c = from[w.SelectedIndex]; if (c != "keep" && Host.HasWorld && MessageBox.Show(f, "Replace the world of your server? The one you have now is kept in the folder \"old worlds\".", f.Text, MessageBoxButtons.YesNo) != DialogResult.Yes) return;
          Host.Cfg["name"] = Regex.Replace(n.Text, @"[^\w \-'!.]", "").Trim(); Host.Cfg["password"] = p.Text.Trim(); Host.Cfg["max"] = (int)m.Value; Core.Store(); await Task.Run(() => { if (c != "keep") Host.NewWorld(c); Host.Start(); });
          Core.Cfg["servers"] = Core.Servers().Where(o => !o.ContainsKey("code") || "" + o["code"] != Host.Code).Concat(new[] { new D { { "name", Host.Name }, { "address", "" }, { "code", Host.Code }, { "key", p.Text.Trim() } } }).ToArray(); Core.Store(); Fill(); worlds(); } }
      catch (Exception x) { Host.State = "Problem: " + x.Message; Core.Log("Server problem: " + x.Message); } finally { wait = false; if (!go.IsDisposed) go.Enabled = true; } }, true); bar.Controls.Add(go);
    bar.Controls.Add(B("Kick (5 minutes)", (s, e) => { if (who.SelectedItem != null) Host.Remove("" + who.SelectedItem, false); })); bar.Controls.Add(B("Ban", (s, e) => { if (who.SelectedItem != null && MessageBox.Show(f, "Ban " + who.SelectedItem + " from your server?", f.Text, MessageBoxButtons.YesNo) == DialogResult.Yes) Host.Remove("" + who.SelectedItem, true); }));
    bar.Controls.Add(B("Lift bans", (s, e) => { var l = Host.BannedNames(); if (l.Length == 0) { MessageBox.Show(f, "Nobody is banned.", f.Text); return; } if (MessageBox.Show(f, "Let these players in again?\n\n" + string.Join("\n", l), f.Text, MessageBoxButtons.YesNo) == DialogResult.Yes) Host.Unban(); })); wide(bar, false);
    Action look = () => { var on = Host.Running; go.Text = on ? "Stop server" : "Start server"; n.Enabled = p.Enabled = m.Enabled = w.Enabled = !on && !wait; st.Text = on && Host.State == "Running" ? Host.Known ? "Running. Give your code to your friends: they click \"Add server\" and type it in. You play too: pick your server in the list and press Play." : "Running, but the main server that knows the codes can't be reached right now. You can play already, friends have to wait." : Host.State; var l = Host.Online(); if (!l.SequenceEqual(who.Items.Cast<object>().Select(o => "" + o))) { who.Items.Clear(); who.Items.AddRange(l); } };
    var tick = new System.Windows.Forms.Timer { Interval = 700 }; tick.Tick += (s, e) => look(); tick.Start(); f.FormClosed += (s, e) => tick.Dispose(); look(); f.Show(this);
  }
  protected override void OnFormClosing(FormClosingEventArgs e) { base.OnFormClosing(e); if (!Host.Running) return;
    if (e.CloseReason == CloseReason.UserClosing && MessageBox.Show(this, "Your server is running. Closing the launcher saves the world and stops the server. Close it?", Text, MessageBoxButtons.YesNo) != DialogResult.Yes) { e.Cancel = true; return; } state.Text = "Saving the world and stopping your server..."; Refresh(); Host.Stop(); }
}
