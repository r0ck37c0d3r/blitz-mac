import Foundation

/// A simulator action `DeviceInteractionService` performs through idb.
enum DeviceAction {
    case tap(x: Double, y: Double, duration: Double? = nil)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double? = nil, delta: Double? = nil)
    case button(ButtonType)
    case inputText(String)
    case key(KeyInput, duration: Double? = nil)
    case describeAll

    enum ButtonType: String, Codable, Sendable {
        case home = "HOME"
        case lock = "LOCK"
        case sideButton = "SIDE_BUTTON"
        case applePay = "APPLE_PAY"
        case siri = "SIRI"
    }

    enum KeyInput: Sendable {
        /// HID keyboard usage code.
        case keycode(Int)
    }
}
