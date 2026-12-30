// Keeps the game from crashing while it starts. The mod loader (UE4SS) writes a 6-byte jump over the start of
// StaticConstructObject_Internal while the game's main thread is running that function all the time. If the main thread is just
// behind the first instruction, it runs half old and half new code. So: hold the main thread until the jump is in, then let go.
// Usage: StartGuard.exe <process id> [log file]     Does nothing at all when the game is another version.
using System; using System.Diagnostics; using System.IO; using System.Runtime.InteropServices; using System.Threading;
public static class StartGuard {
  const long Target = 0x10e5750, Objects = 0x48C4190 + 0x24; static readonly byte[] Old = { 0x48,0x89,0x5c,0x24,0x10, 0x48,0x89,0x74,0x24,0x18, 0x55 };
  static int From = 12822, HoldMs = 150, GapUs = 50, GiveUpMs = 20000;   // objects made before the first hold; one hold; pause between holds; whole job
  [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint a, bool i, int pid);
  [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenThread(uint a, bool i, int tid);
  [DllImport("kernel32.dll")] static extern int SuspendThread(IntPtr t); [DllImport("kernel32.dll")] static extern int ResumeThread(IntPtr t);
  [DllImport("kernel32.dll")] static extern bool GetThreadContext(IntPtr t, IntPtr c); [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  [DllImport("kernel32.dll")] static extern bool ReadProcessMemory(IntPtr p, IntPtr a, byte[] b, IntPtr n, out IntPtr got);
  [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr p, int c, IntPtr[] b, int n, IntPtr r);
  [DllImport("winmm.dll")] static extern int timeBeginPeriod(int ms); [DllImport("winmm.dll")] static extern int timeEndPeriod(int ms);
  static byte[] Read(IntPtr p, long a, int n) { var b = new byte[n]; IntPtr g; return ReadProcessMemory(p, new IntPtr(a), b, new IntPtr(n), out g) && g.ToInt64() == n ? b : null; }
  static bool Same(byte[] a, byte[] b) { if (a == null || b == null) return false; for (int i = 0; i < b.Length; i++) if (a[i] != b[i]) return false; return true; }
  static long Rip(IntPtr t) { IntPtr raw = Marshal.AllocHGlobal(1232 + 16); try { long c = (raw.ToInt64() + 15) & ~15L; for (int i = 0; i < 1232; i += 8) Marshal.WriteInt64(new IntPtr(c + i), 0);
      Marshal.WriteInt32(new IntPtr(c + 0x30), 0x100001); return GetThreadContext(t, new IntPtr(c)) ? Marshal.ReadInt64(new IntPtr(c + 0xF8)) : 0; } finally { Marshal.FreeHGlobal(raw); } }
  static int MainThread(Process g) { int id = 0; DateTime first = DateTime.MaxValue; foreach (ProcessThread t in g.Threads) try { if (t.StartTime < first) { first = t.StartTime; id = t.Id; } } catch {} return id; }

  static void Wait(int us) { var w = Stopwatch.StartNew(); while (w.ElapsedTicks * 1000000.0 / Stopwatch.Frequency < us) Thread.SpinWait(20); }

  // Returns one line about what happened. Never throws and never leaves the game on hold.
  public static string Run(int pid) {
    IntPtr p = IntPtr.Zero, t = IntPtr.Zero; bool held = false; var w = Stopwatch.StartNew(); int holds = 0, unsafeSpots = 0; timeBeginPeriod(1);
    try {
      var g = Process.GetProcessById(pid); p = OpenProcess(0x410, false, pid); if (p == IntPtr.Zero) return "nothing done: cannot open the game";
      var pbi = new IntPtr[6]; if (NtQueryInformationProcess(p, 0, pbi, 48, IntPtr.Zero) != 0) return "nothing done: no process information";
      byte[] q = Read(p, pbi[1].ToInt64() + 0x10, 8); if (q == null) return "nothing done: no base address"; long at = BitConverter.ToInt64(q, 0), code = at + Target;
      if (!Same(Read(p, code, Old.Length), Old)) return "nothing done: another game version, or already changed";
      byte[] h = Read(p, at, 0x400); long end = at + BitConverter.ToUInt32(h, BitConverter.ToInt32(h, 60) + 24 + 56);
      t = OpenThread(0x4A, false, MainThread(g)); if (t == IntPtr.Zero) return "nothing done: cannot open the main thread";
      while (w.ElapsedMilliseconds < GiveUpMs) {
        if (g.HasExited) return "the game closed";
        if (!Same(Read(p, code, Old.Length), Old)) return "too late: the jump went in between two holds, after " + w.ElapsedMilliseconds + " ms";
        byte[] c = Read(p, at + Objects, 4); int made = c == null ? 0 : BitConverter.ToInt32(c, 0);
        if (made < From) { if (made <= 0) Thread.Sleep(1); continue; }
        if (SuspendThread(t) < 0) return "nothing done: cannot hold the main thread"; held = true;
        long r = Rip(t);
        // Only inside the game's own code (not in Windows, where it may own a lock that the loader needs) and not in the bytes being replaced.
        if (r < at || r >= end || (r > code && r < code + 16)) { ResumeThread(t); held = false; unsafeSpots++; Wait(20); continue; }
        made = BitConverter.ToInt32(Read(p, at + Objects, 4), 0); holds++; var one = Stopwatch.StartNew(); 
        while (one.ElapsedMilliseconds < HoldMs) {
          byte[] now = Read(p, code, 16);
          if (now != null && !Same(now, Old)) { Thread.Sleep(3); if (Same(Read(p, code, 16), now)) { ResumeThread(t); held = false;
            return "ok: the jump went in while the game was on hold (" + one.ElapsedMilliseconds + " ms, hold " + holds + ", objects " + made + ", at " + w.ElapsedMilliseconds + " ms, " + unsafeSpots + " spots skipped, rip +" + (r - at).ToString("x") + ")"; } }
          Thread.Sleep(1); }
        ResumeThread(t); held = false; Wait(GapUs);
      }
      return "gave up after " + holds + " holds";
    } catch (Exception e) { return "stopped: " + e.Message; }
    finally { if (held) ResumeThread(t); if (t != IntPtr.Zero) CloseHandle(t); if (p != IntPtr.Zero) CloseHandle(p); timeEndPeriod(1); }
  }
#if !IN_LAUNCHER
  static int Main(string[] a) { int pid; if (a.Length < 1 || !int.TryParse(a[0], out pid)) return 2;
    if (a.Length > 4) { From = int.Parse(a[2]); HoldMs = int.Parse(a[3]); GapUs = int.Parse(a[4]); }   // for tests
    string s = Run(pid); Console.WriteLine(s);
    if (a.Length > 1 && a[1] != "-") try { File.AppendAllText(a[1], DateTime.Now.ToString("HH:mm:ss") + " start guard: " + s + "\n"); } catch {} return s.StartsWith("ok") ? 0 : 1; }
#endif
}
