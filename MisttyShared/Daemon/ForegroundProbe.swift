import Darwin
import Foundation

package struct ForegroundProcess: Equatable, Sendable {
  package init(executable: String, path: String, argv: [String], pid: pid_t) {
    self.executable = executable
    self.path = path
    self.argv = argv
    self.pid = pid
  }

  package let executable: String     // basename, e.g. "nvim"
  package let path: String           // full path, e.g. "/usr/local/bin/nvim"
  package let argv: [String]         // includes argv[0]
  package let pid: pid_t
}

/// Injectable probe so tests can drive the resolver without a real pane.
/// Every closure returns `-1` / `nil` / `[]` for the "unavailable" case.
package struct ForegroundProcessProbe {
  package init(
    foregroundPgid: @escaping () -> pid_t, pidsInPgroup: @escaping (pid_t) -> [pid_t],
    childrenOf: @escaping (pid_t) -> [pid_t], describe: @escaping (pid_t) -> ForegroundProcess?
  ) {
    self.foregroundPgid = foregroundPgid
    self.pidsInPgroup = pidsInPgroup
    self.childrenOf = childrenOf
    self.describe = describe
  }

  package var foregroundPgid: () -> pid_t
  package var pidsInPgroup: (pid_t) -> [pid_t]
  package var childrenOf: (pid_t) -> [pid_t]
  package var describe: (pid_t) -> ForegroundProcess?
}

package enum ForegroundProcessResolver {
  /// Nonisolated entrypoint resolving from a raw foreground pgid, callable
  /// from a libghostty C callback (no `@MainActor` pane needed). Lets the
  /// OSC-52 clipboard callback capture the foreground process *synchronously,
  /// at the instant the read fires* — before the async main-actor hop, by which
  /// time shell integrations (atuin et al.) have run their post-command hooks
  /// and polluted the foreground pgroup, mis-attributing the read.
  package nonisolated static func current(foregroundPgid: pid_t, followForks: Bool = true) -> ForegroundProcess? {
    let probe = ForegroundProcessProbe(
      foregroundPgid: { foregroundPgid },
      pidsInPgroup: Self.pidsInPgroup(_:),
      childrenOf: { followForks ? Self.childrenOf($0) : [] },
      describe: Self.describe(pid:)
    )
    return current(via: probe)
  }

  /// Basenames we treat as "nothing to capture" — plain shells where the
  /// user is at a prompt, plus macOS login-shell wrappers that ghostty
  /// inserts between the spawned command and the actual target process.
  /// On macOS a `cfg.command` pane gets spawned as
  /// `/usr/bin/login -flp $USER /bin/bash --noprofile --norc -c "exec -l $cmd"`,
  /// and login appears to fork rather than fully exec-through, so
  /// `login` (or whatever shim it currently uses) stays as the tracked
  /// pid while the real app runs as a descendant.
  package static let shellExecutables: Set<String> = [
    "bash", "dash", "fish", "ksh", "login", "nu", "sh", "tcsh", "zsh",
  ]

  package static func supportsAgentScroll(_ name: String?) -> Bool {
    name == "claude" || name == "codex"
  }

  /// Network-shell wrappers. When one of these owns the foreground pgroup
  /// the user is in a remote session; any OSC-title-based detection of a
  /// remote program (e.g. nvim) tells us nothing about what's running
  /// locally, and features that assume local control (smart-splits
  /// Ctrl-hjkl passthrough) should be skipped.
  package static let remoteShellExecutables: Set<String> = [
    "ssh", "mosh-client", "et",
  ]

  /// Pure dispatch logic; all I/O lives in the probe closures.
  ///
  /// Strategy: start from the tty's foreground *process group*, enumerate all
  /// pids in that pgroup (`proc_listpids(PROC_PGRP_ONLY,…)`), filter out shells
  /// and wrapper processes, and return the remaining non-shell. This correctly
  /// distinguishes foreground from backgrounded siblings (e.g. a fish
  /// shell with both `nvim` in the foreground and `dark-notify` in the
  /// background — only nvim's pgroup owns the tty) AND unwraps ghostty's
  /// macOS login-shell spawn (`login → [bash →] ssh` inherit login's
  /// pgid; filtering `login` out leaves ssh).
  package static func current(via probe: ForegroundProcessProbe) -> ForegroundProcess? {
    let pgid = probe.foregroundPgid()
    guard pgid > 0 else { return nil }
    let pids = probe.pidsInPgroup(pgid)
    if pids.isEmpty { return nil }
    // Preferred: the pgroup leader (pid == pgid). When a shell forks a
    // command it typically `setpgid(child, child)`s the child, making
    // the command itself the pgroup leader. That's the process the
    // user ran — even when it later spawns helpers (nvim's LSP
    // servers, plugin async jobs) that share the pgroup. Pinning on
    // pgid avoids mis-capture when the kernel's arbitrary ordering of
    // pgroup members happens to place a helper after the leader.
    if pids.contains(pgid), let described = probe.describe(pgid),
       !shellExecutables.contains(described.executable) {
      return descendIntoSameExecutable(from: described, probe: probe)
    }
    // Fallback: the pgroup leader is a shell/wrapper (e.g. ghostty's
    // `login → exec-into-bash → exec-into-ssh` chain leaves `login` as
    // leader). Scan the remaining pgroup members for a non-shell.
    // Kernel ordering usually places leaf processes after parents, so
    // the last non-shell tends to be the one the user cares about.
    var candidate: ForegroundProcess? = nil
    for pid in pids {
      guard let described = probe.describe(pid) else { continue }
      if !shellExecutables.contains(described.executable) {
        candidate = described
      }
    }
    if let candidate { return descendIntoSameExecutable(from: candidate, probe: probe) }
    // All pids in the foreground pgroup are shells/wrappers — user
    // is at a plain prompt.
    return nil
  }

  /// Follow a chain of same-executable children from `start`, returning the
  /// innermost. Handles programs that fork themselves (notably Neovim 0.12+,
  /// which forks into a TUI parent + a server child — both named `nvim`). The
  /// pgroup leader / tty owner is the TUI parent, but `getpid()` called from
  /// inside nvim's Lua runtime returns the server child. Capturing the leaf
  /// aligns Mistty's captured PID with what the user's autocmds see, which
  /// makes `{{pid}}` substitution actually line up with the session files the
  /// user wrote. A no-op for processes that don't self-fork.
  ///
  /// We previously gated the descent on the child sharing the parent's pgid,
  /// reasoning that an outer-nvim opening `:terminal` would spawn an inner
  /// nvim in a different pgid that we shouldn't pick up. Empirically the
  /// nvim --embed server child also lives in its own pgid (varies even
  /// across launches), so the gate was blocking the legitimate case. The
  /// `executable == current.executable` filter is already enough to stop
  /// the descent at shell boundaries (`:terminal` always spawns a shell
  /// before any nested nvim, breaking the same-name chain).
  package static func descendIntoSameExecutable(
    from start: ForegroundProcess, probe: ForegroundProcessProbe
  ) -> ForegroundProcess {
    var current = start
    // Real-world self-fork chains are depth 1 (TUI → server). A small bound
    // keeps us safe against a runaway same-named chain.
    for _ in 0..<4 {
      let children = probe.childrenOf(current.pid)
      guard let sameNamed = children.lazy
        .compactMap(probe.describe)
        .first(where: { $0.executable == current.executable })
      else { break }
      current = sameNamed
    }
    return current
  }

  // MARK: - Real-syscall helpers

  package static func childrenOf(_ parent: pid_t) -> [pid_t] {
    listPids(type: UInt32(PROC_PPID_ONLY), info: UInt32(parent))
  }

  /// All pids that belong to the given process group. Backs the production
  /// probes' `pidsInPgroup`, which `current(via:)` uses to enumerate the
  /// foreground pgroup.
  package static func pidsInPgroup(_ pgid: pid_t) -> [pid_t] {
    listPids(type: UInt32(PROC_PGRP_ONLY), info: UInt32(pgid))
  }

  /// Shared helper around `proc_listpids(type, info, buf, bufsize)` — the
  /// tricky bit is that the size is in BYTES, both for the first probe
  /// call (size = 0 returns required bytes) and the populated call
  /// (returns bytes actually written). Divide by stride to get pid count.
  ///
  /// Inherent POSIX TOCTOU: between the size-probe call and the
  /// populated call, processes can fork or exit. If the set grows, the
  /// second call truncates silently (newly-added pids missing); if it
  /// shrinks, the buffer contains trailing zeros which the `filter` on
  /// the caller side strips. We accept this — the state-restoration
  /// path reads capture at save time, and missing a brand-new pid or
  /// including a just-exited one is rare and self-healing (next save
  /// tick picks up the new reality).
  private static func listPids(type: UInt32, info: UInt32) -> [pid_t] {
    let byteCount = proc_listpids(type, info, nil, 0)
    guard byteCount > 0 else { return [] }
    let pidCapacity = Int(byteCount) / MemoryLayout<pid_t>.stride
    var buf = [pid_t](repeating: 0, count: pidCapacity)
    let actualBytes = buf.withUnsafeMutableBufferPointer { ptr in
      proc_listpids(type, info, ptr.baseAddress, byteCount)
    }
    guard actualBytes > 0 else { return [] }
    let n = Int(actualBytes) / MemoryLayout<pid_t>.stride
    return Array(buf.prefix(n).filter { $0 > 0 })
  }

  /// Resolve `pid` to a full `ForegroundProcess` via `proc_pidpath` +
  /// `KERN_PROCARGS2`. Returns nil if either call fails.
  package static func describe(pid: pid_t) -> ForegroundProcess? {
    // PROC_PIDPATHINFO_MAXSIZE = 4 * MAXPATHLEN = 4096; the macro is not importable by Swift.
    var pathBuf = [CChar](repeating: 0, count: 4096)
    let n = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
    guard n > 0 else { return nil }
    let path = pathBuf.withUnsafeBufferPointer { buf in
      String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    let executable = (path as NSString).lastPathComponent
    let rawArgv = Self.readArgv(pid: pid) ?? [executable]
    let argv = Self.stripLoginShellDash(rawArgv, executable: executable)
    return ForegroundProcess(executable: executable, path: path, argv: argv, pid: pid)
  }

  /// Normalize argv[0] for login-shell invocations. POSIX convention is
  /// that when argv[0] is prefixed with `-` the process is being invoked
  /// as a login shell. Ghostty's macOS `cfg.command` path wraps the user
  /// command as `bash -c "exec -l ssh …"`, which leaves the spawned ssh
  /// process with argv `["-ssh", "host"]`. On restore we replay argv via
  /// the user's interactive shell, which then treats `-ssh` as a literal
  /// command name and fails. Strip the leading dash when the remaining
  /// suffix matches the resolved executable basename — that way we only
  /// touch the login-shell marker case, not genuine CLI flags.
  package static func stripLoginShellDash(_ argv: [String], executable: String) -> [String] {
    guard let first = argv.first,
          first.hasPrefix("-"),
          String(first.dropFirst()) == executable
    else { return argv }
    var copy = argv
    copy[0] = executable
    return copy
  }

  /// Read argv via `sysctl [CTL_KERN, KERN_PROCARGS2, pid]`. Layout:
  /// `int argc` (aligned), `argv[0]`, `argv[1]`, ..., `env[0]`, ...,
  /// all nul-terminated. We return only the first `argc` strings after the
  /// int header. Falls back to nil on malformed buffer.
  package static func readArgv(pid: pid_t) -> [String]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    // First pass: size
    if sysctl(&mib, 3, nil, &size, nil, 0) != 0 || size < MemoryLayout<Int32>.size {
      return nil
    }
    var buf = [UInt8](repeating: 0, count: size)
    if sysctl(&mib, 3, &buf, &size, nil, 0) != 0 { return nil }
    return buf.withUnsafeBufferPointer { ptr in
      let base = ptr.baseAddress!
      let argc = base.withMemoryRebound(to: Int32.self, capacity: 1) { $0.pointee }
      var offset = MemoryLayout<Int32>.size
      // Skip the executable-path echo (no leading nuls on modern macOS —
      // exec_path starts immediately after the argc int).
      while offset < size && base[offset] != 0 { offset += 1 }
      offset += 1  // past the nul terminator
      // Skip alignment padding between exec_path and argv[0].
      while offset < size && base[offset] == 0 { offset += 1 }
      var result: [String] = []
      var remaining = Int(argc)
      while remaining > 0 && offset < size {
        let start = offset
        while offset < size && base[offset] != 0 { offset += 1 }
        if offset >= size { return nil }
        let bytes = Array(ptr[start..<offset])
        let s = String(bytes: bytes, encoding: .utf8) ?? ""
        result.append(s)
        offset += 1
        remaining -= 1
      }
      return result.isEmpty ? nil : result
    }
  }
}
