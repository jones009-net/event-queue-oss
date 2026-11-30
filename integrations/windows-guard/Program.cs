using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace EventQ.WindowGuard {
  internal static class Json {
    public static string Write(object value) { return new JavaScriptSerializer().Serialize(value); }
    public static Dictionary<string, object> Read(string text) {
      if (text == null || text.Length > 8192) throw new GuardException("GUARD_PROTOCOL_INVALID");
      var value = new JavaScriptSerializer { MaxJsonLength = 8192, RecursionLimit = 8 }.DeserializeObject(text) as Dictionary<string, object>;
      if (value == null) throw new GuardException("GUARD_PROTOCOL_INVALID"); return value;
    }
    public static string String(Dictionary<string, object> value, string key) { object item; return value.TryGetValue(key, out item) ? item as string : null; }
    public static string Line(TextReader reader) {
      var line = new StringBuilder();
      while (true) {
        int item = reader.Read();
        if (item < 0) return line.Length == 0 ? null : line.ToString();
        if (item == 10) return line.ToString().TrimEnd('\r');
        if (line.Length >= 8192) throw new GuardException("GUARD_PROTOCOL_INVALID");
        line.Append((char)item);
      }
    }
  }
  internal sealed class Config {
    public string Path, Secret, PipeName; public SecurityIdentifier Sid;
    public static Config Load(string path) {
      if (String.IsNullOrWhiteSpace(path) || !System.IO.Path.IsPathRooted(path)) throw new GuardException("GUARD_CONFIG_INVALID");
      string full = System.IO.Path.GetFullPath(path);
      if (new FileInfo(full).Length > 8192) throw new GuardException("GUARD_CONFIG_INVALID");
      var data = Json.Read(File.ReadAllText(full, Encoding.UTF8));
      string secret = Json.String(data, "secret"), pipe = Json.String(data, "pipeName"); Guid parsed;
      if (secret == null || !Regex.IsMatch(secret, "^[A-Za-z0-9_-]{43,128}$") || pipe == null ||
          !pipe.StartsWith("EventQ-Guard-", StringComparison.Ordinal) || !Guid.TryParseExact(pipe.Substring(13), "D", out parsed))
        throw new GuardException("GUARD_CONFIG_INVALID");
      return new Config { Path = full, Secret = secret, Sid = WindowsIdentity.GetCurrent().User,
        PipeName = pipe + "-session-" + Process.GetCurrentProcess().SessionId.ToString() };
    }
  }
  internal sealed class FileReceipts : IReceipts {
    public bool WasArmed { get; set; }
    readonly string path; public FileReceipts(string path) { this.path = path; }
    public IList<Receipt> Load() {
      if (!File.Exists(path)) return new List<Receipt>();
      if (new FileInfo(path).Length > 262144) throw new GuardException("GUARD_JOURNAL_INVALID");
      string text = File.ReadAllText(path, Encoding.UTF8);
      if (text.Length > 262144) throw new GuardException("GUARD_JOURNAL_INVALID");
      var root = new JavaScriptSerializer { MaxJsonLength = 262144, RecursionLimit = 8 }.DeserializeObject(text) as Dictionary<string, object>;
      object value;
      if (root == null || !root.TryGetValue("version", out value) || Convert.ToInt32(value) != 1 ||
          !root.TryGetValue("receipts", out value) || !(value is object[])) throw new GuardException("GUARD_JOURNAL_INVALID");
      object armed; bool hasArmed = root.TryGetValue("armed", out armed);
      if (hasArmed && !(armed is bool)) throw new GuardException("GUARD_JOURNAL_INVALID");
      WasArmed = hasArmed && (bool)armed;
      var result = new List<Receipt>(); var seen = new HashSet<long>();
      foreach (object item in (object[])value) {
        var row = item as Dictionary<string, object>; long handle, start; int pid; object enabled, visible;
        if (row == null || !Int64.TryParse(Json.String(row, "hwnd"), out handle) || handle == 0 ||
            !Int64.TryParse(Json.String(row, "processStartTime"), out start) || start <= 0 ||
            !Int32.TryParse(Json.String(row, "pid"), out pid) || pid <= 0 ||
            !row.TryGetValue("wasEnabled", out enabled) || !(enabled is bool) ||
            !row.TryGetValue("wasVisible", out visible) || !(visible is bool) || result.Count >= 256) throw new GuardException("GUARD_JOURNAL_INVALID");
        if (!seen.Add(handle)) throw new GuardException("GUARD_JOURNAL_INVALID");
        int show = row.TryGetValue("showCommand", out value) ? Convert.ToInt32(value) : 1;
        result.Add(new Receipt { Identity = new WindowIdentity { Handle = handle, Pid = pid, ProcessStartTime = start },
          WasEnabled = (bool)enabled, WasVisible = (bool)visible, ShowCommand = show });
      }
      return result;
    }
    public void Save(IList<Receipt> receipts) {
      if (receipts.Count > 256) throw new GuardException("GUARD_WINDOW_LIMIT");
      var rows = receipts.Select(r => new { hwnd = r.Identity.Handle.ToString(), pid = r.Identity.Pid.ToString(),
        processStartTime = r.Identity.ProcessStartTime.ToString(), wasEnabled = r.WasEnabled, wasVisible = r.WasVisible, showCommand = r.ShowCommand }).ToArray();
      string temporary = path + ".tmp-" + Guid.NewGuid().ToString("N");
      try {
        using (var file = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None, 4096, FileOptions.WriteThrough)) {
          byte[] bytes = new UTF8Encoding(false).GetBytes(Json.Write(new { version = 1, armed = WasArmed, receipts = rows }) + "\n");
          file.Write(bytes, 0, bytes.Length); file.Flush(true);
        }
        if (File.Exists(path)) File.Replace(temporary, path, null); else File.Move(temporary, path);
      } finally { if (File.Exists(temporary)) File.Delete(temporary); }
    }
  }
  internal static class Native {
    internal delegate bool EnumCallback(IntPtr hwnd, IntPtr parameter);
    internal delegate void WinEventCallback(IntPtr hook, uint type, IntPtr hwnd, int objectId, int childId, uint thread, uint time);
    [StructLayout(LayoutKind.Sequential)] internal struct Point { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] internal struct Rect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] internal struct Placement { public int Length, Flags, ShowCommand; public Point MinPosition, MaxPosition; public Rect NormalPosition; }
    [DllImport("user32.dll")] internal static extern bool EnumWindows(EnumCallback callback, IntPtr parameter);
    [DllImport("user32.dll")] internal static extern uint GetWindowThreadProcessId(IntPtr hwnd, out int pid);
    [DllImport("user32.dll")] internal static extern bool IsWindow(IntPtr hwnd);
    [DllImport("user32.dll")] internal static extern bool IsWindowEnabled(IntPtr hwnd);
    [DllImport("user32.dll")] internal static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] internal static extern bool EnableWindow(IntPtr hwnd, bool enabled);
    [DllImport("user32.dll")] internal static extern bool ShowWindow(IntPtr hwnd, int command);
    [DllImport("user32.dll")] internal static extern bool GetWindowPlacement(IntPtr hwnd, ref Placement placement);
    [DllImport("user32.dll")] internal static extern IntPtr SetWinEventHook(uint first, uint last, IntPtr module, WinEventCallback callback, uint pid, uint thread, uint flags);
    [DllImport("user32.dll")] internal static extern bool UnhookWinEvent(IntPtr hook);
    [DllImport("kernel32.dll", SetLastError = true)] internal static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")] internal static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll")] internal static extern bool ProcessIdToSessionId(int pid, out uint session);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] internal static extern bool QueryFullProcessImageName(IntPtr process, int flags, StringBuilder name, ref int size);
    [DllImport("kernel32.dll")] internal static extern bool GetProcessTimes(IntPtr process, out long created, out long exited, out long kernel, out long user);
    [DllImport("advapi32.dll", SetLastError = true)] internal static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)] internal static extern bool GetTokenInformation(IntPtr token, int kind, IntPtr data, int length, out int required);
  }
  internal sealed class NativeWindows : IWindows {
    readonly string sid; readonly uint session; public int DetectionFailures { get; private set; }
    public NativeWindows(SecurityIdentifier sid) { this.sid = sid.Value; session = (uint)Process.GetCurrentProcess().SessionId; }
    WindowIdentity ProcessIdentity(int pid, bool reportFailure) {
      uint candidateSession;
      if (!Native.ProcessIdToSessionId(pid, out candidateSession)) { if (reportFailure) DetectionFailures++; return null; }
      if (candidateSession != session) return null;
      IntPtr process = Native.OpenProcess(0x1000, false, pid);
      if (process == IntPtr.Zero) { if (reportFailure) DetectionFailures++; return null; }
      IntPtr token = IntPtr.Zero, buffer = IntPtr.Zero;
      try {
        var name = new StringBuilder(32768); int size = name.Capacity; long created, exited, kernel, user;
        if (!Native.QueryFullProcessImageName(process, 0, name, ref size) || !System.IO.Path.IsPathRooted(name.ToString()) ||
            !String.Equals(System.IO.Path.GetFileName(name.ToString()), "Spotify.exe", StringComparison.OrdinalIgnoreCase) ||
            !Native.GetProcessTimes(process, out created, out exited, out kernel, out user) ||
            !Native.OpenProcessToken(process, 8, out token)) { if (reportFailure) DetectionFailures++; return null; }
        int required; Native.GetTokenInformation(token, 1, IntPtr.Zero, 0, out required);
        if (required <= 0 || required > 65536) { if (reportFailure) DetectionFailures++; return null; }
        buffer = Marshal.AllocHGlobal(required);
        if (!Native.GetTokenInformation(token, 1, buffer, required, out required)) { if (reportFailure) DetectionFailures++; return null; }
        if (new SecurityIdentifier(Marshal.ReadIntPtr(buffer)).Value != sid) return null;
        return new WindowIdentity { Pid = pid, ProcessStartTime = created };
      } catch { if (reportFailure) DetectionFailures++; return null; }
      finally { if (buffer != IntPtr.Zero) Marshal.FreeHGlobal(buffer); if (token != IntPtr.Zero) Native.CloseHandle(token); Native.CloseHandle(process); }
    }
    WindowSnapshot Snapshot(WindowIdentity identity) {
      IntPtr hwnd = new IntPtr(identity.Handle); int pid;
      if (!Native.IsWindow(hwnd)) return null; Native.GetWindowThreadProcessId(hwnd, out pid);
      if (pid != identity.Pid) return null;
      var placement = new Native.Placement { Length = Marshal.SizeOf(typeof(Native.Placement)) };
      int show = Native.GetWindowPlacement(hwnd, ref placement) ? placement.ShowCommand : 1;
      return new WindowSnapshot { Identity = identity, Enabled = Native.IsWindowEnabled(hwnd), Visible = Native.IsWindowVisible(hwnd), ShowCommand = show };
    }
    public IList<WindowSnapshot> Enumerate() {
      DetectionFailures = 0;
      var processes = new Dictionary<int, WindowIdentity>();
      foreach (Process process in Process.GetProcessesByName("Spotify")) {
        try { var identity = ProcessIdentity(process.Id, true); if (identity != null) processes[process.Id] = identity; }
        finally { process.Dispose(); }
      }
      var result = new List<WindowSnapshot>();
      bool enumerated = Native.EnumWindows(delegate(IntPtr hwnd, IntPtr unused) {
        try {
          int pid; Native.GetWindowThreadProcessId(hwnd, out pid); WindowIdentity process;
          if (processes.TryGetValue(pid, out process)) {
            var window = Snapshot(new WindowIdentity { Handle = hwnd.ToInt64(), Pid = pid, ProcessStartTime = process.ProcessStartTime });
            if (window != null) result.Add(window);
          }
        } catch { } return true;
      }, IntPtr.Zero); if (!enumerated) DetectionFailures++; return result;
    }
    public WindowSnapshot Read(WindowIdentity identity) {
      WindowIdentity process = ProcessIdentity(identity.Pid, false);
      return process == null || process.ProcessStartTime != identity.ProcessStartTime ? null : Snapshot(identity);
    }
    public bool Disable(WindowIdentity id) {
      if (Read(id) == null) return false;
      Native.EnableWindow(new IntPtr(id.Handle), false); // BOOL means previous state, not success.
      WindowSnapshot result = Read(id); return result != null && !result.Enabled;
    }
    public bool Hide(WindowIdentity id) {
      if (Read(id) == null) return false; Native.ShowWindow(new IntPtr(id.Handle), 0);
      WindowSnapshot result = Read(id); return result != null && !result.Visible;
    }
    public bool Enable(WindowIdentity id) {
      if (Read(id) == null) return false; Native.EnableWindow(new IntPtr(id.Handle), true);
      WindowSnapshot result = Read(id); return result != null && result.Enabled;
    }
    public bool Show(WindowIdentity id, int command) {
      if (Read(id) == null) return false;
      Native.ShowWindow(new IntPtr(id.Handle), command == 2 || command == 6 || command == 7 ? 7 : 8);
      WindowSnapshot result = Read(id); return result != null && result.Visible;
    }
  }
  internal sealed class Broker : IDisposable {
    readonly Config config; readonly GuardEngine engine; readonly Control dispatcher; readonly ApplicationContext context;
    readonly object controllerGate = new object(); readonly NotifyIcon tray;
    readonly List<IntPtr> hooks = new List<IntPtr>(); Native.WinEventCallback winEvent;
    bool controller; volatile bool closing; int pendingReconcile; NamedPipeServerStream activePipe;
    public Broker(Config config, bool dryRun) {
      this.config = config; context = new ApplicationContext(); dispatcher = new Control(); IntPtr ignored = dispatcher.Handle;
      engine = new GuardEngine(dryRun ? (IWindows)new FakeWindows() : new NativeWindows(config.Sid),
        dryRun ? (IReceipts)new MemoryReceipts() : new FileReceipts(config.Path + ".receipts.json"));
      if (!dryRun) {
        var menu = new ContextMenu();
        menu.MenuItems.Add("Event-Q öffnen", delegate { try { Process.Start("http://127.0.0.1:8787/organizer"); } catch { } });
        menu.MenuItems.Add("Wiederherstellung", delegate {
          MessageBox.Show("Event-Q erneut starten und mit dem Veranstalter-Passwort entsperren.\nDie Spotify-Fenster bleiben bis dahin gesperrt.\nWindows-Medientasten und andere Spotify-Geräte bleiben ausserhalb dieser Sperre.",
            "Event-Q Spotify-Sperre", MessageBoxButtons.OK, MessageBoxIcon.Information);
        });
        tray = new NotifyIcon { Icon = SystemIcons.Shield, Text = "Event-Q Spotify-Sperre", ContextMenu = menu, Visible = true };
        winEvent = delegate(IntPtr hook, uint type, IntPtr hwnd, int objectId, int childId, uint thread, uint time) {
          try {
            if (closing || !engine.Locked || hwnd == IntPtr.Zero || (type != 3 && objectId != 0) ||
                Interlocked.Exchange(ref pendingReconcile, 1) != 0) return;
            dispatcher.BeginInvoke((Action)delegate {
              Interlocked.Exchange(ref pendingReconcile, 0);
              try { if (!closing && engine.Locked) engine.Reconcile(); } catch { }
            });
          } catch { Interlocked.Exchange(ref pendingReconcile, 0); }
        };
        try { AddHook(3, 3); AddHook(0x8000, 0x8002); }
        catch { foreach (IntPtr hook in hooks) Native.UnhookWinEvent(hook); tray.Dispose(); dispatcher.Dispose(); context.Dispose(); throw; }
      }
      controller = true;
      if (engine.Locked) engine.Reconcile();
    }
    void AddHook(uint first, uint last) {
      IntPtr hook = Native.SetWinEventHook(first, last, IntPtr.Zero, winEvent, 0, 0, 0);
      if (hook == IntPtr.Zero) throw new GuardException("GUARD_EVENT_HOOK_FAILED"); hooks.Add(hook);
    }
    internal static object Execute(GuardEngine engine, string action) {
      if (action == "lock") engine.Lock();
      else if (action == "unlock") engine.Unlock();
      else if (action == "shutdown") engine.Disarm();
      else if (action != "status" && action != "shutdown") throw new GuardException("GUARD_COMMAND_REJECTED");
      return new { locked = engine.Locked, protectedWindows = engine.ProtectedWindows, available = true, armed = engine.Armed, failures = engine.Failures };
    }
    string Request(string line, out bool stop) {
      stop = false; var request = Json.Read(line);
      string id = Json.String(request, "id"), action = Json.String(request, "action");
      if (id == null || !Regex.IsMatch(id, "^[A-Za-z0-9_-]{1,128}$") || request.Count != 2 ||
          !(new[] { "lock", "unlock", "status", "shutdown" }).Contains(action)) throw new GuardException("GUARD_PROTOCOL_INVALID");
      string response = (string)dispatcher.Invoke((Func<string>)delegate {
        try { return Json.Write(new { id = id, ok = true, value = Execute(engine, action) }); }
        catch (GuardException error) { return Json.Write(new { id = id, ok = false, error = new { code = error.Code } }); }
        catch { return Json.Write(new { id = id, ok = false, error = new { code = "GUARD_OPERATION_FAILED" } }); }
      });
      stop = action == "shutdown" && Object.Equals(Json.Read(response)["ok"], true); return response;
    }
    void Detached() {
      lock (controllerGate) { controller = false; }
      try { dispatcher.BeginInvoke((Action)delegate {
        if (engine.Armed) {
          engine.Disconnected();
          if (tray != null) tray.ShowBalloonTip(5000, "Spotify bleibt gesperrt", "Event-Q erneut starten und als Veranstalter entsperren.", ToolTipIcon.Info);
        } else Stop();
      }); } catch { }
    }
    void Stop() { if (!closing) { closing = true; context.ExitThread(); } }
    public void Run() {
      new Thread(delegate() {
        try {
          Console.Out.WriteLine(Json.Write(new { type = "ready", protocol = 1 })); Console.Out.Flush();
          string line;
          while ((line = Json.Line(Console.In)) != null) {
            bool stop; Console.Out.WriteLine(Request(line, out stop)); Console.Out.Flush();
            if (stop) { dispatcher.BeginInvoke((Action)Stop); return; }
          }
        } catch { } finally { if (!closing) Detached(); }
      }) { IsBackground = true }.Start();
      new Thread(PipeLoop) { IsBackground = true }.Start(); Application.Run(context);
    }
    void PipeLoop() {
      while (!closing) {
        var security = new PipeSecurity(); security.SetAccessRuleProtection(true, false); security.SetOwner(config.Sid);
        security.AddAccessRule(new PipeAccessRule(config.Sid, PipeAccessRights.FullControl, AccessControlType.Allow));
        try {
          using (var server = new NamedPipeServerStream(config.PipeName, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.None, 4096, 4096, security)) {
            activePipe = server; server.WaitForConnection();
            using (var reader = new StreamReader(server, new UTF8Encoding(false), false, 4096, true))
            using (var writer = new StreamWriter(server, new UTF8Encoding(false), 4096, true) { AutoFlush = true }) {
              bool claimed = false;
              try {
                var hello = Json.Read(Json.Line(reader)); object protocol;
                bool authenticated = hello.Count == 3 && Json.String(hello, "type") == "hello" &&
                  hello.TryGetValue("protocol", out protocol) && Object.Equals(protocol, 1) && FixedEquals(config.Secret, Json.String(hello, "secret"));
                lock (controllerGate) { if (authenticated && !controller && !closing) { controller = true; claimed = true; } }
                if (!claimed) continue;
                writer.WriteLine(Json.Write(new { type = "ready", protocol = 1 }));
                string line;
                while ((line = Json.Line(reader)) != null) {
                  bool stop; writer.WriteLine(Request(line, out stop));
                  if (stop) { dispatcher.BeginInvoke((Action)Stop); return; }
                }
              } finally { if (claimed && !closing) Detached(); }
            }
          }
        } catch { if (!closing) Thread.Sleep(100); } finally { activePipe = null; }
      }
    }
    public static bool FixedEquals(string expected, string supplied) {
      if (supplied == null || supplied.Length != expected.Length) return false;
      int difference = 0; for (int i = 0; i < expected.Length; i++) difference |= expected[i] ^ supplied[i]; return difference == 0;
    }
    public void Dispose() {
      closing = true; try { if (activePipe != null) activePipe.Dispose(); } catch { }
      foreach (IntPtr hook in hooks) Native.UnhookWinEvent(hook);
      if (tray != null) tray.Dispose(); dispatcher.Dispose(); context.Dispose();
    }
  }
  internal static class Program {
    static int Proxy(Config config) {
      using (var pipe = new NamedPipeClientStream(".", config.PipeName, PipeDirection.InOut, PipeOptions.None)) {
        pipe.Connect(5000);
        using (var reader = new StreamReader(pipe, new UTF8Encoding(false), false, 4096, true))
        using (var writer = new StreamWriter(pipe, new UTF8Encoding(false), 4096, true) { AutoFlush = true }) {
          writer.WriteLine(Json.Write(new { type = "hello", protocol = 1, secret = config.Secret }));
          string ready = Json.Line(reader); var response = Json.Read(ready);
          if (Json.String(response, "type") != "ready" || !Object.Equals(response["protocol"], 1)) throw new GuardException("GUARD_CONNECTION_FAILED");
          Console.Out.WriteLine(ready); Console.Out.Flush(); string line;
          while ((line = Json.Line(Console.In)) != null) {
            writer.WriteLine(line); string result = Json.Line(reader);
            if (result == null) throw new GuardException("GUARD_CONNECTION_FAILED");
            Console.Out.WriteLine(result); Console.Out.Flush();
            if (Json.String(Json.Read(line), "action") == "shutdown" && Object.Equals(Json.Read(result)["ok"], true)) break;
          }
        }
      } return 0;
    }
    [STAThread] static int Main(string[] args) {
      Console.OutputEncoding = new UTF8Encoding(false);
      try {
        if (args.Length == 1 && args[0] == "--self-test") return GuardSelfTest.Run();
        bool dry = args.Length == 3 && args[2] == "--dry-run";
        if ((args.Length != 2 && !dry) || args[0] != "--config") throw new GuardException("GUARD_CONFIG_INVALID");
        Config config = Config.Load(args[1]);
        if (dry) config.PipeName += "-DRY-RUN"; // Cannot proxy to or control the live daemon.
        var security = new MutexSecurity(); security.SetAccessRuleProtection(true, false);
        security.AddAccessRule(new MutexAccessRule(config.Sid, MutexRights.FullControl, AccessControlType.Allow)); bool created;
        using (var mutex = new Mutex(false, "Local\\" + config.PipeName, out created, security)) {
          if (!created) return Proxy(config);
          Application.EnableVisualStyles(); using (var broker = new Broker(config, dry)) broker.Run();
        } return 0;
      } catch (GuardException error) { Console.Out.WriteLine(Json.Write(new { type = "error", error = new { code = error.Code } })); return 1; }
      catch { Console.Out.WriteLine(Json.Write(new { type = "error", error = new { code = "GUARD_START_FAILED" } })); return 1; }
    }
  }
}
