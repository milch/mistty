import CryptoKit
import Foundation
import MisttyShared

struct ProgramResumeReports {
  private let token: String
  private var lastAccepted: [pid_t: Int] = [:]

  init(token: String) {
    self.token = token
  }

  struct Update {
    let pid: pid_t
    let record: ProgramResumeSnapshot?
  }

  mutating func parse(_ body: Data, now: Int) -> Update? {
    let suffixLength = ":mac=".utf8.count + SHA256.byteCount * 2
    guard body.count > suffixLength, body.count <= 2048 - "7577;".utf8.count else { return nil }
    let signed = body.dropLast(suffixLength)
    let digest = SHA256.hash(data: signed + Data(":\(token)".utf8))
    let mac = digest.map { String(format: "%02x", $0) }.joined()
    guard body.suffix(suffixLength).elementsEqual(":mac=\(mac)".utf8) else { return nil }

    var fields: [Substring: Substring] = [:]
    var malformed = false
    for pair in String(decoding: signed, as: UTF8.self).split(separator: ":", omittingEmptySubsequences: false) {
      let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2, fields[parts[0]] == nil else {
        malformed = true
        continue
      }
      fields[parts[0]] = parts[1]
    }
    guard let timestamp = fields["time"], let time = Int(timestamp), time > 0,
      String(time) == timestamp, (now - 60...now + 60).contains(time),
      let owner = fields["pid"], let pid = pid_t(owner), pid > 0, String(pid) == owner,
      time >= lastAccepted[pid, default: 0]
    else { return nil }

    let remove = Update(pid: pid, record: nil)
    guard !malformed, fields["mac"] == nil,
      fields.allSatisfy({ key, value in
        key.wholeMatch(of: /[a-z]+/) != nil && value.wholeMatch(of: #/[A-Za-z0-9_.,+/=-]*/#) != nil
      })
    else { return remove }
    if let need = fields["need"] {
      let known: Set<Substring> = ["pid", "time", "mac", "argv", "cwd", "clear", "need"]
      guard need.split(separator: ",", omittingEmptySubsequences: false).allSatisfy(known.contains)
      else { return remove }
    }
    var cwd: String?
    if let raw = fields["cwd"] {
      guard let directory = Self.decode(raw), ProgramResumeSnapshot.validDirectory(directory) else { return remove }
      cwd = directory
    }
    let record: ProgramResumeSnapshot?
    if let raw = fields["argv"] {
      let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
      guard fields["clear"] == nil, parts.count <= 64 else { return remove }
      let argv = parts.compactMap(Self.decode)
      let candidate = ProgramResumeSnapshot(uid: getuid(), argv: argv, cwd: cwd)
      guard argv.count == parts.count, candidate.isValid else { return remove }
      record = candidate
    } else {
      guard fields["clear"] == "1" else { return remove }
      record = nil
    }
    lastAccepted = lastAccepted.filter { $0.value >= now - 60 }
    lastAccepted[pid] = time
    return Update(pid: pid, record: record)
  }

  private static func decode(_ value: Substring) -> String? {
    var encoded = String(value)
    if !encoded.contains("=") {
      encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
    }
    guard let data = Data(base64Encoded: encoded), data.base64EncodedString() == encoded else { return nil }
    return String(data: data, encoding: .utf8)
  }
}
