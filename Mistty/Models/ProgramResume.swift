import CryptoKit
import Darwin
import Foundation
import MisttyShared

@MainActor
@Observable
final class ProgramResume {
  private(set) var record: ProgramResumeSnapshot?
  @ObservationIgnored private var reports: ProgramResumeReports?
  @ObservationIgnored private var owner: pid_t?
  @ObservationIgnored private var exitSource: (any DispatchSourceProcess)?

  func start() -> String? {
    guard ProgramResumeSnapshot.supported else { return nil }
    let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "=", with: "")
    reports = ProgramResumeReports(token: token)
    return token
  }

  func receive(_ body: Data, foregroundPgid: pid_t) {
    let now = Int(Date().timeIntervalSince1970)
    guard let update = reports?.parse(body, now: now) else { return }
    let pid = update.pid
    guard var next = update.record,
      let process = Self.process(pid), Self.belongsToJob(process, foregroundPgid)
    else {
      if owner == pid { clear() }
      return
    }

    if next.cwd == nil, let path = Self.directory(pid), ProgramResumeSnapshot.validDirectory(path) {
      next.ownerDirectory = path
    }
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
    source.setEventHandler { [weak self, weak source] in
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
        guard let self, let source, self.exitSource === source else { return }
        self.clear()
      }
    }
    source.activate()
    guard let current = Self.process(pid),
      current.pbi_start_tvsec == process.pbi_start_tvsec,
      current.pbi_start_tvusec == process.pbi_start_tvusec
    else {
      source.cancel()
      if owner == pid { clear() }
      return
    }
    exitSource?.cancel()
    exitSource = source
    owner = pid
    record = next
  }

  func prepare(_ saved: ProgramResumeSnapshot) -> URL? {
    guard saved.isValid else { return nil }
    let directory: URL
    if let cwd = saved.cwd {
      guard let url = Self.existingDirectory(cwd) else { return nil }
      directory = url
    } else {
      directory = saved.ownerDirectory.flatMap(Self.existingDirectory)
        ?? FileManager.default.homeDirectoryForCurrentUser
    }
    record = saved
    return directory
  }

  func takePending() -> ProgramResumeSnapshot? {
    guard owner == nil else { return nil }
    defer { record = nil }
    return record
  }

  func stop() {
    reports = nil
    clear()
  }

  private func clear() {
    exitSource?.cancel()
    exitSource = nil
    owner = nil
    record = nil
  }

  private static func existingDirectory(_ path: String) -> URL? {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue
    else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true)
  }

  private static func process(_ pid: pid_t) -> proc_bsdinfo? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
      info.pbi_status != SZOMB, info.pbi_uid == getuid(), info.pbi_ruid == getuid()
    else { return nil }
    return info
  }

  private static func belongsToJob(_ process: proc_bsdinfo, _ group: pid_t) -> Bool {
    guard group > 0 else { return false }
    var current = process
    for _ in 0..<32 {
      if current.pbi_pgid == group { return true }
      guard current.pbi_ppid > 1, let parent = Self.process(pid_t(current.pbi_ppid)) else { break }
      current = parent
    }
    return false
  }

  private static func directory(_ pid: pid_t) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
      String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
    }
  }
}
