import os

package enum AgentTrace {
  #if DEBUG
  private static let logger = Logger(subsystem: "com.mistty.app.dev", category: "Agent")
  #endif

  package static func log(_ paneID: Int, _ message: @autoclosure () -> String) {
    #if DEBUG
    let detail = message()
    logger.notice("pane=\(paneID) \(detail, privacy: .public)")
    #endif
  }
}
