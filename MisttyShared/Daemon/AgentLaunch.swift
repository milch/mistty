import Darwin
import Foundation

package struct AgentLaunch: Sendable {
  package let identity: PaneIdentity
  package let generation: UUID
  package let pid: pid_t
  private enum Session {
    case unbound, active(String), ended
  }

  private var session: Session = .unbound
  package var sessionID: String? {
    guard case .active(let id) = session else { return nil }
    return id
  }
  private let startTime: (seconds: UInt64, microseconds: UInt64)?

  package init(identity: PaneIdentity, generation: UUID, pid: pid_t) {
    self.identity = identity
    self.generation = generation
    self.pid = pid
    startTime = Self.liveStartTime(of: pid)
  }

  package func accepts(_ identity: PaneIdentity, generation: UUID) -> Bool {
    self.identity == identity && self.generation == generation
  }

  package mutating func bindSession(_ id: String?, starting: Bool) -> Bool {
    switch session {
    case .active(let current): return current == id
    case .ended: guard starting else { return false }
    case .unbound: if id == nil { return !starting }
    }
    guard let id, !id.isEmpty else { return false }
    session = .active(id)
    return true
  }

  package mutating func endSession() {
    session = .ended
  }

  package var isAlive: Bool {
    guard let startTime, let currentStart = Self.liveStartTime(of: pid) else { return false }
    return startTime == currentStart
  }

  package var supportsClaudePermissionRecovery: Bool {
    var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
    let executable = String(decoding: path.prefix { $0 != 0 }, as: UTF8.self)
    return Self.supportsClaudePermissionRecovery(at: executable)
  }

  package static func supportsClaudePermissionRecovery(at executable: String) -> Bool {
    let path = executable.split(separator: "/")
    let suffix = Array(path.suffix(4))
    let version: Substring
    if suffix.dropLast().suffix(2).elementsEqual(["claude", "versions"]), let release = suffix.last {
      version = release
    } else if suffix.elementsEqual(["claude.app", "Contents", "MacOS", "claude"]),
      path.dropLast(5).suffix(3).elementsEqual(["claude", "versions", "bundles"]),
      let release = path.dropLast(4).last
    {
      version = release.prefix { $0 != "@" }
    } else if suffix.count == 4, suffix[0] == "Caskroom", suffix[3] == "claude",
      ["claude-code", "claude-code@latest"].contains(suffix[1])
    {
      version = suffix[2]
    } else {
      return false
    }

    let components = version.split(separator: ".", omittingEmptySubsequences: false)
    guard components.count == 3 else { return false }
    let numbers = components.compactMap { component -> UInt? in
      guard let number = UInt(component), String(number) == component else { return nil }
      return number
    }
    return numbers.count == 3 && !numbers.lexicographicallyPrecedes([2, 1, 335])
  }

  private static func liveStartTime(of pid: pid_t) -> (seconds: UInt64, microseconds: UInt64)? {
    guard pid > 0 else { return nil }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
      info.pbi_status != SZOMB
    else { return nil }
    return (info.pbi_start_tvsec, info.pbi_start_tvusec)
  }
}
