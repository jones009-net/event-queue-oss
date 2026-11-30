using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;

namespace EventQ.WindowGuard {
  internal sealed class FakeWindows : IWindows {
    public readonly Dictionary<long, WindowSnapshot> Items = new Dictionary<long, WindowSnapshot>();
    public readonly List<string> Calls = new List<string>();
    public Action BeforeEnumerate;
    public bool FailDisable, LieShow;
    public int DetectionFailures { get; set; }
    public static WindowIdentity Copy(WindowIdentity value) { return new WindowIdentity { Handle = value.Handle, Pid = value.Pid, ProcessStartTime = value.ProcessStartTime }; }
    public static WindowSnapshot Copy(WindowSnapshot value) { return new WindowSnapshot { Identity = Copy(value.Identity), Enabled = value.Enabled, Visible = value.Visible, ShowCommand = value.ShowCommand }; }
    public WindowSnapshot Add(long handle, bool enabled, bool visible) {
      var window = new WindowSnapshot { Identity = new WindowIdentity { Handle = handle, Pid = (int)handle + 100, ProcessStartTime = handle + 1000 },
        Enabled = enabled, Visible = visible };
      Items[handle] = window; return window;
    }
    public IList<WindowSnapshot> Enumerate() { if (BeforeEnumerate != null) BeforeEnumerate(); return Items.Values.Select(Copy).ToList(); }
    public WindowSnapshot Read(WindowIdentity id) {
      WindowSnapshot value; return Items.TryGetValue(id.Handle, out value) && value.Identity.Same(id) ? Copy(value) : null;
    }
    public bool Disable(WindowIdentity id) { Calls.Add("disable:" + id.Handle); if (Read(id) == null || FailDisable) return false; Items[id.Handle].Enabled = false; return true; }
    public bool Hide(WindowIdentity id) { Calls.Add("hide:" + id.Handle); if (Read(id) == null) return false; Items[id.Handle].Visible = false; return true; }
    public bool Enable(WindowIdentity id) { Calls.Add("enable:" + id.Handle); if (Read(id) == null) return false; Items[id.Handle].Enabled = true; return true; }
    public bool Show(WindowIdentity id, int command) { Calls.Add("show:" + id.Handle); if (Read(id) == null) return false; if (!LieShow) Items[id.Handle].Visible = true; return true; }
  }
  internal sealed class MemoryReceipts : IReceipts {
    public bool WasArmed { get; set; }
    public IList<Receipt> Values = new List<Receipt>(); public bool FailSave; public int Saves;
    public IList<Receipt> Load() { return Values.Select(r => new Receipt { Identity = FakeWindows.Copy(r.Identity),
      WasEnabled = r.WasEnabled, WasVisible = r.WasVisible, ShowCommand = r.ShowCommand }).ToList(); }
    public void Save(IList<Receipt> values) {
      Saves++; if (FailSave) throw new IOException("Synthetic failure");
      Values = values.Select(r => new Receipt { Identity = FakeWindows.Copy(r.Identity), WasEnabled = r.WasEnabled,
        WasVisible = r.WasVisible, ShowCommand = r.ShowCommand }).ToList();
    }
  }
  internal static class GuardSelfTest {
    static int passed, failed;
    static void Require(bool value) { if (!value) throw new Exception("Assertion failed"); }
    static void Error(Action action, string code) {
      try { action(); } catch (GuardException error) { Require(error.Code == code); return; }
      throw new Exception("Expected guard failure");
    }
    static void Test(string name, Action action) {
      try { action(); passed++; }
      catch (Exception error) { failed++; Console.Error.WriteLine("FAIL " + name + " (" + error.GetType().Name + ")"); }
    }
    public static int Run() {
      Test("unarmed startup never mutates windows", delegate {
        var windows = new FakeWindows(); windows.Add(1, true, true);
        var engine = new GuardEngine(windows, new MemoryReceipts());
        Require(!engine.Locked && !engine.Armed && windows.Calls.Count == 0);
      });
      Test("lock hides and disables visible Spotify window with durable preimage", delegate {
        var windows = new FakeWindows(); var window = windows.Add(1, true, true); var journal = new MemoryReceipts();
        var engine = new GuardEngine(windows, journal); engine.Lock();
        Require(!window.Enabled && !window.Visible && journal.Values.Count == 1 && journal.Values[0].WasEnabled && journal.Values[0].WasVisible);
      });
      Test("hidden Chromium/message windows remain untouched", delegate {
        var windows = new FakeWindows(); var hidden = windows.Add(2, true, false);
        var engine = new GuardEngine(windows, new MemoryReceipts()); engine.Lock();
        Require(windows.Calls.Count == 0 && hidden.Enabled && engine.ProtectedWindows == 0);
      });
      Test("unlock restores only originally enabled and visible states", delegate {
        var windows = new FakeWindows(); var normal = windows.Add(1, true, true); var disabled = windows.Add(2, false, true);
        var engine = new GuardEngine(windows, new MemoryReceipts()); engine.Lock(); engine.Unlock();
        Require(normal.Enabled && normal.Visible && !disabled.Enabled && disabled.Visible && !engine.Locked);
        Require(!windows.Calls.Contains("enable:2") && engine.ProtectedWindows == 0);
      });
      Test("new mini-player event reconciliation protects new window", delegate {
        var windows = new FakeWindows(); windows.Add(1, true, true); var engine = new GuardEngine(windows, new MemoryReceipts());
        engine.Lock(); var mini = windows.Add(2, true, true); engine.Reconcile();
        Require(!mini.Visible && !mini.Enabled && engine.ProtectedWindows == 2);
      });
      Test("repeated lock is idempotent", delegate {
        var windows = new FakeWindows(); windows.Add(1, true, true); var engine = new GuardEngine(windows, new MemoryReceipts());
        engine.Lock(); int count = windows.Calls.Count; engine.Lock(); Require(count == windows.Calls.Count);
      });
      Test("PID reuse cannot restore another process window", delegate {
        var windows = new FakeWindows(); var window = windows.Add(1, true, true); var engine = new GuardEngine(windows, new MemoryReceipts());
        engine.Lock(); window.Identity = new WindowIdentity { Handle = 1, Pid = 999, ProcessStartTime = 555 };
        windows.Calls.Clear(); engine.Unlock(); Require(windows.Calls.Count == 0);
      });
      Test("process creation-time reuse cannot restore replacement window", delegate {
        var windows = new FakeWindows(); var window = windows.Add(1, true, true); var engine = new GuardEngine(windows, new MemoryReceipts());
        engine.Lock(); window.Identity.ProcessStartTime++; windows.Calls.Clear(); engine.Unlock(); Require(windows.Calls.Count == 0);
      });
      Test("reused visible HWND observed during enumeration is guarded in same reconcile", delegate {
        var windows = new FakeWindows(); windows.Add(1, true, true); var engine = new GuardEngine(windows, new MemoryReceipts()); engine.Lock();
        windows.BeforeEnumerate = delegate { windows.BeforeEnumerate = null; var replacement = windows.Add(1, true, true); replacement.Identity.ProcessStartTime += 9; };
        engine.Reconcile(); Require(!windows.Items[1].Enabled && !windows.Items[1].Visible);
      });
      Test("broker crash recovery retains original restoration receipt", delegate {
        var windows = new FakeWindows(); var window = windows.Add(1, true, true); var journal = new MemoryReceipts();
        new GuardEngine(windows, journal).Lock(); var recovered = new GuardEngine(windows, journal);
        Require(recovered.Armed && recovered.Locked); recovered.Unlock(); Require(window.Enabled && window.Visible && journal.Values.Count == 0);
      });
      Test("journal failure forbids native changes and is reported", delegate {
        var windows = new FakeWindows(); var window = windows.Add(1, true, true); var journal = new MemoryReceipts { FailSave = true };
        var engine = new GuardEngine(windows, journal); Error(engine.Lock, "GUARD_JOURNAL_FAILED");
        Require(windows.Calls.Count == 0 && window.Enabled && window.Visible && engine.Failures > 0);
        try { engine.Reconcile(); } catch (GuardException error) { Require(error.Code == "GUARD_JOURNAL_FAILED"); }
        Require(windows.Calls.Count == 0 && engine.Failures > 0);
        journal.FailSave = false; engine.Reconcile(); Require(!window.Enabled && !window.Visible && engine.Failures == 0);
      });
      Test("failed native protection cannot report healthy success", delegate {
        var windows = new FakeWindows { FailDisable = true }; windows.Add(1, true, true);
        var engine = new GuardEngine(windows, new MemoryReceipts()); Error(engine.Lock, "GUARD_PROTECTION_INCOMPLETE"); Require(engine.Failures > 0);
      });
      Test("unlock independently verifies final visibility before discarding receipt", delegate {
        var windows = new FakeWindows(); windows.Add(1, true, true); var journal = new MemoryReceipts();
        var engine = new GuardEngine(windows, journal); engine.Lock(); windows.LieShow = true;
        Error(engine.Unlock, "GUARD_RESTORE_INCOMPLETE"); Require(engine.Locked && engine.Failures > 0 && journal.Values.Count > 0);
      });
      Test("unarmed EOF does not activate protection", delegate {
        var windows = new FakeWindows(); windows.Add(1, true, true); var engine = new GuardEngine(windows, new MemoryReceipts());
        engine.Disconnected(); Require(!engine.Locked && windows.Calls.Count == 0);
      });
      Test("armed disconnect relocks after temporary unlock", delegate {
        var windows = new FakeWindows(); var window = windows.Add(1, true, true); var engine = new GuardEngine(windows, new MemoryReceipts());
        engine.Lock(); engine.Unlock(); engine.Disconnected(); Require(engine.Locked && !window.Enabled && !window.Visible);
      });
      Test("shutdown is denied while locked", delegate {
        var engine = new GuardEngine(new FakeWindows(), new MemoryReceipts()); engine.Lock();
        Error(delegate { Broker.Execute(engine, "shutdown"); }, "GUARD_LOCKED");
      });
      Test("unknown action never becomes a native operation", delegate {
        var windows = new FakeWindows(); var engine = new GuardEngine(windows, new MemoryReceipts());
        Error(delegate { Broker.Execute(engine, "kill"); }, "GUARD_COMMAND_REJECTED"); Require(windows.Calls.Count == 0);
      });
      Test("bounded transport line rejects excessive input", delegate {
        Error(delegate { Json.Line(new StringReader(new string('x', 8193))); }, "GUARD_PROTOCOL_INVALID");
        Require(Json.Line(new StringReader("ok\r\n")) == "ok");
      });
      Test("secret comparison rejects wrong and truncated credentials", delegate {
        Require(Broker.FixedEquals("expected", "expected") && !Broker.FixedEquals("expected", "expecte") && !Broker.FixedEquals("expected", "ExpecteD"));
      });
      Test("armed marker survives an empty receipt journal after authorized unlock", delegate {
        var windows = new FakeWindows(); var window = windows.Add(1, true, true); var journal = new MemoryReceipts();
        var first = new GuardEngine(windows, journal); first.Lock(); first.Unlock();
        Require(journal.Values.Count == 0 && journal.WasArmed);
        var recovered = new GuardEngine(windows, journal); Require(recovered.Locked && recovered.Armed);
        recovered.Reconcile(); Require(!window.Enabled && !window.Visible);
        recovered.Unlock(); Broker.Execute(recovered, "shutdown"); Require(!journal.WasArmed);
      });
      Test("native detection failures are explicit partial protection", delegate {
        var windows = new FakeWindows { DetectionFailures = 1 };
        var engine = new GuardEngine(windows, new MemoryReceipts());
        Error(engine.Lock, "GUARD_PROTECTION_INCOMPLETE"); Require(engine.Failures > 0);
      });
      Console.Out.WriteLine(Json.Write(new { type = "self-test", passed = passed, failed = failed, nativeWindowsTouched = false }));
      return failed == 0 ? 0 : 1;
    }
  }
}
