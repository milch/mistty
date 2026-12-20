import Foundation

package enum UpgradeAction: String, Codable, Sendable { case keepOwner, exitWhenIdle }

package enum UpgradePolicy {
    package static func decide(activeSessions: Int, attached: Bool, newerBundle: Bool) -> UpgradeAction {
        activeSessions == 0 && !attached && newerBundle ? .exitWhenIdle : .keepOwner
    }

    package static func isNewer(_ candidate: String?, than owner: String) -> Bool {
        func version(_ value: String) -> [UInt]? {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...3).contains(parts.count) else { return nil }
            var numbers = [UInt](repeating: 0, count: 3)
            for (index, part) in parts.enumerated() {
                guard part.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt(part) else { return nil }
                numbers[index] = number
            }
            return numbers
        }
        guard let candidate, let new = version(candidate), let old = version(owner) else { return false }
        return old.lexicographicallyPrecedes(new)
    }
}
