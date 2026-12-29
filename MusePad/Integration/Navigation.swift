import Foundation

enum RoomPhase: String {
    case idle, connect, listen, think, speak, wait, incoming, music, sleep
}

enum RoomPanel: Int, CaseIterable, Identifiable {
    case widgets = -1, center = 0, chat = 1
    var id: Int { rawValue }
}
