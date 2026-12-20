import Foundation

/// Axis of a split node. Horizontal splits place children left/right; vertical splits place them top/bottom.
public enum SplitDirectionSnapshot: String, Codable, Sendable {
  case horizontal
  case vertical
}

public struct AgentSessionSnapshot: Codable, Sendable, Equatable {
  public enum Completion: String, Codable, Sendable {
    case unread, reviewed
  }

  public let agent: String
  public let sessionID: String
  public let completion: Completion?

  public init(agent: String, sessionID: String, completion: Completion? = nil) {
    self.agent = agent
    self.sessionID = sessionID
    self.completion = completion
  }

  public var resumeCommand: String? {
    guard sessionID.utf8.count == 36, UUID(uuidString: sessionID) != nil else { return nil }
    switch agent {
    case "claude": return #""$MISTTY_BIN_DIR/claude" --resume \#(sessionID)"#
    case "codex": return #""$MISTTY_BIN_DIR/codex" resume \#(sessionID) --no-daemon"#
    default: return nil
    }
  }
}

public struct PaneSnapshot: Codable, Sendable, Equatable {
  /// Stable identity; set once at snapshot time and never mutated.
  public let id: Int
  /// Initial directory used when the pane was originally created.
  public var directory: URL?
  /// Live OSC 7 CWD at save time. Used as the spawn directory on restore.
  public var currentWorkingDirectory: URL?
  public var captured: CapturedProcess?
  public var agentSession: AgentSessionSnapshot?
  public var programResume: ProgramResumeSnapshot?

  public init(
    id: Int,
    directory: URL? = nil,
    currentWorkingDirectory: URL? = nil,
    captured: CapturedProcess? = nil,
    agentSession: AgentSessionSnapshot? = nil,
    programResume: ProgramResumeSnapshot? = nil
  ) {
    self.id = id
    self.directory = directory
    self.currentWorkingDirectory = currentWorkingDirectory
    self.captured = captured
    self.agentSession = agentSession
    self.programResume = programResume
  }
}

public indirect enum LayoutNodeSnapshot: Codable, Sendable, Equatable {
  case leaf(pane: PaneSnapshot)
  case split(
    direction: SplitDirectionSnapshot,
    a: LayoutNodeSnapshot,
    b: LayoutNodeSnapshot,
    ratio: Double
  )
}
