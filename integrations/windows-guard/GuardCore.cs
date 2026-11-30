using System;
using System.Collections.Generic;
using System.Linq;

namespace EventQ.WindowGuard {
  internal sealed class WindowIdentity {
    public long Handle; public int Pid; public long ProcessStartTime;
    public string Key { get { return Handle.ToString(); } }
    public bool Same(WindowIdentity other) {
      return other != null && Handle == other.Handle && Pid == other.Pid && ProcessStartTime == other.ProcessStartTime;
    }
  }
  internal sealed class WindowSnapshot {
    public WindowIdentity Identity; public bool Enabled; public bool Visible; public int ShowCommand = 1;
  }
  internal sealed class Receipt {
    public WindowIdentity Identity; public bool WasEnabled; public bool WasVisible; public int ShowCommand;
  }
  internal interface IWindows {
    int DetectionFailures { get; }
    IList<WindowSnapshot> Enumerate();
    WindowSnapshot Read(WindowIdentity identity);
    bool Disable(WindowIdentity identity);
    bool Hide(WindowIdentity identity);
    bool Enable(WindowIdentity identity);
    bool Show(WindowIdentity identity, int showCommand);
  }
  internal interface IReceipts {
    bool WasArmed { get; set; }
    IList<Receipt> Load();
    void Save(IList<Receipt> receipts);
  }
  internal sealed class GuardException : Exception {
    public string Code;
    public GuardException(string code) : base(code) { Code = code; }
  }
  internal sealed class GuardEngine {
    readonly IWindows windows;
    readonly IReceipts journal;
    readonly Dictionary<string, Receipt> receipts = new Dictionary<string, Receipt>();
    public bool Locked { get; private set; }
    public bool Armed { get; private set; }
    public int Failures { get; private set; }
    public int ProtectedWindows { get { return receipts.Count; } }

    public GuardEngine(IWindows windows, IReceipts journal) {
      this.windows = windows; this.journal = journal;
      foreach (Receipt receipt in journal.Load()) {
        if (receipt == null || receipt.Identity == null) throw new GuardException("GUARD_JOURNAL_INVALID");
        if (receipts.ContainsKey(receipt.Identity.Key)) throw new GuardException("GUARD_JOURNAL_INVALID");
        if (windows.Read(receipt.Identity) != null) receipts[receipt.Identity.Key] = receipt;
      }
      // A prior intent journal means protection was already activated. A new
      // process must not take disabled windows as somebody else's baseline.
      if (journal.WasArmed || receipts.Count > 0) { Armed = true; Locked = true; }
    }
    void Persist() {
      try { journal.WasArmed = Armed; journal.Save(receipts.Values.ToList()); }
      catch { Failures++; throw new GuardException("GUARD_JOURNAL_FAILED"); }
    }
    public void Lock() {
      Armed = true; Locked = true; Persist();
      Reconcile();
      if (Failures > 0) throw new GuardException("GUARD_PROTECTION_INCOMPLETE");
    }
    public void Reconcile() {
      if (!Locked) return;
      Failures = 0;
      foreach (Receipt receipt in receipts.Values.ToList()) {
        if (windows.Read(receipt.Identity) == null) {
          receipts.Remove(receipt.Identity.Key);
          Persist();
        }
      }
      IList<WindowSnapshot> candidates;
      try { candidates = windows.Enumerate(); Failures += windows.DetectionFailures; }
      catch { Failures++; throw new GuardException("GUARD_DETECTION_FAILED"); }
      foreach (WindowSnapshot window in candidates) {
        Receipt receipt;
        receipts.TryGetValue(window.Identity.Key, out receipt);
        if (receipt != null && !receipt.Identity.Same(window.Identity)) {
          receipts.Remove(window.Identity.Key); Persist(); receipt = null;
        }
        if (receipt == null) {
          // Invisible Chromium/message windows do not expose a guest UI. Never
          // disable them just because they belong to Spotify's process.
          if (!window.Visible) continue;
          receipt = new Receipt { Identity = window.Identity, WasEnabled = window.Enabled,
            WasVisible = window.Visible, ShowCommand = window.ShowCommand };
          receipts.Add(window.Identity.Key, receipt);
          // Persist the pre-image before touching a native window. Recovery
          // validates HWND + PID + creation time + current user/session again.
          Persist();
        }
        try {
          WindowSnapshot current = windows.Read(receipt.Identity);
          if (current == null) continue;
          if (current.Enabled || current.Visible) Persist(); // Retry a failed intent save before any mutation.
          if (current.Enabled && !windows.Disable(receipt.Identity)) Failures++;
          current = windows.Read(receipt.Identity);
          if (current != null && current.Visible && !windows.Hide(receipt.Identity)) Failures++;
          current = windows.Read(receipt.Identity);
          if (current != null && (current.Enabled || current.Visible)) Failures++;
        } catch { Failures++; }
      }
    }
    public void Unlock() {
      Locked = false; Failures = 0;
      foreach (Receipt receipt in receipts.Values.ToList()) {
        try {
          WindowSnapshot current = windows.Read(receipt.Identity);
          if (current == null) { receipts.Remove(receipt.Identity.Key); Persist(); continue; }
          bool restored = true;
          if (receipt.WasEnabled && !current.Enabled) restored = windows.Enable(receipt.Identity);
          current = windows.Read(receipt.Identity);
          if (current == null) { receipts.Remove(receipt.Identity.Key); Persist(); continue; }
          if (receipt.WasVisible && !current.Visible) restored = windows.Show(receipt.Identity, receipt.ShowCommand) && restored;
          current = windows.Read(receipt.Identity);
          if (current == null) { receipts.Remove(receipt.Identity.Key); Persist(); continue; }
          restored = restored && (!receipt.WasEnabled || current.Enabled) && (!receipt.WasVisible || current.Visible);
          if (restored) { receipts.Remove(receipt.Identity.Key); Persist(); }
          else Failures++;
        } catch { Failures++; }
      }
      if (Failures > 0) {
        Locked = true;
        int restorationFailures = Failures;
        try { Reconcile(); } catch { }
        Failures += restorationFailures;
        throw new GuardException("GUARD_RESTORE_INCOMPLETE");
      }
      Persist();
    }
    public void Disarm() {
      if (Locked) throw new GuardException("GUARD_LOCKED");
      Armed = false; Persist();
    }
    public void Disconnected() {
      if (!Armed) return;
      Locked = true;
      try { Reconcile(); } catch { Failures++; }
    }
  }
}
