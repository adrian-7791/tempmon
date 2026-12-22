import ActivityKit

struct OBDAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var coolant: Int        // -1 = necunoscut
        var voltage: Double?
        var connected: Bool
    }
    var name: String
}
