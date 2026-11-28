import Foundation

public struct NASBackgroundTaskInventory: Codable, Sendable {
    public struct Task: Codable, Sendable {
        public let taskid, api: String
        public let finished: Bool?
    }
    public let observedAt: Date
    public let tasks: [Task]
    public var unfinishedCount: Int { tasks.filter { $0.finished != true }.count }
    public var allObservedTasksFinished: Bool { unfinishedCount == 0 }

    static func decode(_ data: Data) throws -> NASBackgroundTaskInventory {
        struct Page: Decodable { let total, offset: Int; let tasks: [Task] }
        struct Envelope: Decodable { let success: Bool; let data: Page }
        let value = try JSONDecoder().decode(Envelope.self, from: data)
        guard value.success, value.data.offset == 0, value.data.total == value.data.tasks.count,
              value.data.total <= 100_000, Set(value.data.tasks.map(\.taskid)).count == value.data.total,
              value.data.tasks.allSatisfy({ !$0.taskid.isEmpty && $0.api.hasPrefix("SYNO.FileStation.") }) else { throw SynologyNASError.invalidResponse }
        return .init(observedAt: Date(), tasks: value.data.tasks)
    }
}
