import Foundation

/// Gestures the MCP device tools performed, for the simulator touch overlay
/// (`TouchOverlayView`) to draw. The tools record events in-process; each event
/// is dropped after its `expiryInterval`.
@MainActor
@Observable
final class GestureOverlayModel {
    private(set) var liveEvents: [GestureVisualizationEvent] = []
    private var recentEventIDs: Set<String> = []

    init() {}

    func record(_ event: GestureVisualizationEvent) {
        guard event.validateForLiveRendering(), event.isRenderableInBlitz else { return }
        guard !recentEventIDs.contains(event.id) else { return }

        recentEventIDs.insert(event.id)
        liveEvents.append(event)

        let eventID = event.id
        DispatchQueue.main.asyncAfter(deadline: .now() + event.expiryInterval) { [weak self] in
            self?.liveEvents.removeAll { $0.id == eventID }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.recentEventIDs.remove(eventID)
        }
    }

    func tearDown() {
        recentEventIDs.removeAll()
        liveEvents.removeAll()
    }

    func events(for deviceID: String?) -> [GestureVisualizationEvent] {
        guard let deviceID, !deviceID.isEmpty else { return [] }
        return liveEvents.filter { $0.target.deviceId == deviceID }
    }
}
