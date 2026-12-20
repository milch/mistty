import MisttyShared

typealias ForegroundProcess = MisttyShared.ForegroundProcess
typealias ForegroundProcessProbe = MisttyShared.ForegroundProcessProbe
typealias ForegroundProcessResolver = MisttyShared.ForegroundProcessResolver

extension ForegroundProcessResolver {
  @MainActor
  static func current(for pane: MisttyPane) -> ForegroundProcess? {
    current(foregroundPgid: pane.foregroundPgid)
  }
}
