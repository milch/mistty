import Foundation

public struct ProgramResumeSnapshot: Codable, Equatable, Sendable {
  public let uid: uid_t
  public let argv: [String]
  public let cwd: String?
  public var ownerDirectory: String?

  public init(uid: uid_t, argv: [String], cwd: String? = nil) {
    self.uid = uid
    self.argv = argv
    self.cwd = cwd
  }

  public static var supported: Bool {
    getuid() != 0 && getuid() == geteuid() && issetugid() == 0
  }

  public var isValid: Bool {
    guard Self.supported, uid == getuid(), let name = argv.first,
      !name.isEmpty, argv.count <= 64, argv.allSatisfy(Self.validText)
    else { return false }
    if name.utf8.first != UInt8(ascii: "/") {
      guard name.utf8.first != UInt8(ascii: "-"),
        !name.utf8.contains(UInt8(ascii: "/")), !name.utf8.contains(UInt8(ascii: "\\")),
        name.prefixMatch(of: /[a-zA-Z]:/) == nil
      else { return false }
    }
    return [cwd, ownerDirectory].compactMap { $0 }.allSatisfy(Self.validDirectory)
  }

  public static func validDirectory(_ path: String) -> Bool {
    path.utf8.first == UInt8(ascii: "/") && validText(path)
  }

  private static func validText(_ text: String) -> Bool {
    !text.unicodeScalars.contains { $0.value < 32 || (127...159).contains($0.value) }
  }
}
