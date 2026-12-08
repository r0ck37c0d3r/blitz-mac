import Foundation

/// Deletes files under `~/.blitz` that older Blitz versions created and nothing
/// uses any more. Runs at launch. Literal, known paths only.
enum RetiredFileCleanup {
    /// Paths relative to `~/.blitz`.
    static let retiredPaths = [
        // Python launcher that only started the retired blitz-iphone MCP server.
        "bin/blitz-detached-mcp",
        // Datagram socket the gesture overlay listened on; overlay events are now in-process.
        "gesture-events.sock",
    ]

    static func run(root: URL = BlitzPaths.root, fileManager fm: FileManager = .default) {
        for path in retiredPaths {
            let url = root.appendingPathComponent(path)
            if ProjectPathGuard.lexists(url, fm) {
                try? fm.removeItem(at: url)
            }
        }
    }
}
