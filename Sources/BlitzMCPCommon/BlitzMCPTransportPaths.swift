import Darwin
import Foundation

public enum BlitzMCPTransportPaths {
    public static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".blitz")
    }

    public static var helper: URL {
        root.appendingPathComponent("blitz-macos-mcp")
    }

    public static var bridgeScript: URL {
        root.appendingPathComponent("blitz-mcp-bridge.sh")
    }

    /// Owner-only (0700) folder that holds the app's MCP socket.
    public static var socketDirectory: URL {
        root.appendingPathComponent("run", isDirectory: true)
    }

    /// Unix socket the app listens on and the helper connects to:
    /// `~/.blitz/run/mcp.sock`. If that path does not fit `sun_path` (a very
    /// long home folder path), the per-user temporary folder from
    /// `confstr(_CS_DARWIN_USER_TEMP_DIR)` is used instead; it is 0700 and the
    /// same for the app and the helper, whatever their environment. If even
    /// that does not fit, binding fails with a message naming the path.
    public static var socket: URL {
        socket(home: root)
    }

    public static func socket(home root: URL) -> URL {
        let preferred = root.appendingPathComponent("run", isDirectory: true)
            .appendingPathComponent("mcp.sock")
        if preferred.path.utf8.count <= BlitzMCPSocketIO.maxPathLength {
            return preferred
        }
        if let temp = userTemporaryDirectory {
            let fallback = temp.appendingPathComponent("blitz-mcp.sock")
            if fallback.path.utf8.count <= BlitzMCPSocketIO.maxPathLength {
                return fallback
            }
        }
        return preferred
    }

    /// The `/tmp` socket older versions used; removed at launch if it is ours.
    public static var retiredTmpSocket: URL {
        URL(fileURLWithPath: "/tmp/blitz-mcp-\(getuid()).sock")
    }

    private static var userTemporaryDirectory: URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard length > 0, length <= buffer.count else { return nil }
        return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
    }
}
