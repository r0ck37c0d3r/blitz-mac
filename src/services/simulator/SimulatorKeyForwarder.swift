import Foundation

/// Sends keys typed into the simulator view to the simulator one at a time, in
/// the order they were typed. One `Task` per key could reorder fast typing,
/// because separate tasks reach the `DeviceInteractionService` actor in any order.
final class SimulatorKeyForwarder: Sendable {
    enum Key: Sendable, Equatable {
        case hid(Int)
        case text(String)
    }

    private let continuation: AsyncStream<(Key, String)>.Continuation
    private let worker: Task<Void, Never>

    init(interaction: DeviceInteractionService) {
        let (stream, continuation) = AsyncStream<(Key, String)>.makeStream()
        self.continuation = continuation
        worker = Task {
            for await (key, udid) in stream {
                switch key {
                case .hid(let code):
                    _ = try? await interaction.execute(.key(.keycode(code)), udid: udid)
                case .text(let text):
                    _ = try? await interaction.execute(.inputText(text), udid: udid)
                }
            }
        }
    }

    deinit {
        continuation.finish()
        worker.cancel()
    }

    func send(_ key: Key, udid: String) {
        continuation.yield((key, udid))
    }

    /// The key Blitz can send for typed characters, or nil when idb cannot type
    /// them (idb types printable ASCII only); the caller then lets the event pass.
    static func key(forCharacters characters: String?) -> Key? {
        guard let characters, !characters.isEmpty,
              characters.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else { return nil }
        return .text(characters)
    }
}
