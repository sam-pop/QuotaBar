import Foundation

/// A lock around one test-double field that `@Sendable` seam closures mutate off the main
/// actor — `refreshAll` fetches every account in parallel, so two `fetchUsage` stubs can
/// append to the same array at once (an unlocked append there double-freed the buffer).
/// `_modify` holds the lock across in-place mutation, so `x.append(_)` and `x += 1` stay
/// atomic and call sites read like plain properties. A class, so the double's own storage
/// is never written concurrently — only the value inside, under the lock.
/// `NSLock` rather than `Mutex`: the deployment target is macOS 13.
@propertyWrapper
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(wrappedValue: Value) { value = wrappedValue }

    var wrappedValue: Value {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
        _modify {
            lock.lock()
            defer { lock.unlock() }
            yield &value
        }
    }
}
