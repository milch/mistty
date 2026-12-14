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

  mutating func bindSession(_ id: String) -> Bool {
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
