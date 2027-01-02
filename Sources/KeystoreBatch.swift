import Foundation

/// Run one confirmed batch under the caller's maintenance token. Only
/// the first and last steps reset authorization. Each row uses the
/// device's native key gate and can extend its rolling window.
struct KeystoreBatch {
    typealias Reply = (Bool) -> Void
    let current: () -> Bool
    enum Boundary {
        case start, finish

        // Only a batch that has run can leave a new device grant behind.
        var requiresCleanup: Bool { self == .finish }
    }
    let reset: (Boundary, @escaping Reply) -> Void

    func run(count: Int, row: @escaping (Int, @escaping Reply) -> Void,
             completion: @escaping (Int, Bool) -> Void) {
        guard count > 0 else { completion(0, true); return }
        func next(_ completed: Int, proceed: Bool) {
            guard current() else { completion(completed, false); return }
            guard proceed, completed < count else {
                reset(.finish) { clean in completion(completed, clean && current()) }
                return
            }
            row(completed) { success in
                next(completed + (success ? 1 : 0), proceed: success)
            }
        }
        guard current() else { completion(0, false); return }
        reset(.start) { ready in
            guard ready else { completion(0, false); return }
            next(0, proceed: true)
        }
    }
}
