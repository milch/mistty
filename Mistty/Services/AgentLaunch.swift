import Darwin
import Foundation
import MisttyShared

struct AgentLaunch: Sendable {
  let identity: PaneIdentity
  let generation: UUID
  let pid: pid_t
  private(set) var sessionID: String?
  private let startTime: (seconds: UInt64, microseconds: UInt64)?

  init(identity: PaneIdentity, generation: UUID, pid: pid_t) {
    self.identity = identity
    self.generation = generation
    self.pid = pid
    startTime = Self.liveStartTime(of: pid)
  }

  func accepts(_ identity: PaneIdentity, generation: UUID) -> Bool {
    self.identity == identity && self.generation == generation
  }

  mutating func bindSession(_ id: String?) -> Bool {
    guard let id else { return sessionID == nil }
    guard !id.isEmpty else { return false }
    if let sessionID {
      return sessionID == id
    }
    sessionID = id
    return true
  }

  var isAlive: Bool {
    guard let startTime, let currentStart = Self.liveStartTime(of: pid) else { return false }
    return startTime == currentStart
  }

  var supportsClaudePermissionRecovery: Bool {
    var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
    let executable = String(decoding: path.prefix { $0 != 0 }, as: UTF8.self)
    return Self.supportsClaudePermissionRecovery(at: executable)
  }

  static func supportsClaudePermissionRecovery(at executable: String) -> Bool {
    let suffix = Array(executable.split(separator: "/").suffix(4))
    let version: Substring
    if suffix.dropLast().suffix(2).elementsEqual(["claude", "versions"]), let release = suffix.last {
      version = release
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
