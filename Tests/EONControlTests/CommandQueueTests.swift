import EONKit
import Foundation
import Testing
@testable import EONControl

/// Answers like an EON615, always after a hop through the main queue as CoreBluetooth does.
@MainActor
private final class FakePort: SpeakerPort {
    struct Failure: Error {}

    let speaker = Speaker(id: UUID(), name: "JBLEON615.1")
    var values: [Command: [UInt8]]
    var failingWrites: Set<Command> = []
    var failingReads: Set<Command> = []
    var onWritten: (Command) -> Void = { _ in }
    private(set) var written: [Command] = []
    private(set) var sendTimes: [ContinuousClock.Instant] = []
    private(set) var answerTimes: [ContinuousClock.Instant] = []
    private(set) var disconnects = 0
    private(set) var queue: CommandQueue!
    private var requested: Command?

    init(_ state: SpeakerState) {
        values = Dictionary(uniqueKeysWithValues: state.payloads().map { ($0.0, $0.1) })
        queue = CommandQueue(port: self, speaker: speaker)
    }

    func send(_ packet: Data) {
        sendTimes.append(.now)
        let bytes = [UInt8](packet)
        let command = Command(rawValue: bytes[6])!
        let payload = Array(bytes[8...])
        DispatchQueue.main.async { [self] in
            answerTimes.append(.now)
            if command == .readRequest {
                requested = Command(rawValue: payload[2])
                queue.didWrite(error: nil)
            } else if failingWrites.contains(command) {
                queue.didWrite(error: Failure())
            } else {
                values[command] = payload
                written.append(command)
                onWritten(command)
                queue.didWrite(error: nil)
            }
        }
    }

    func readResponse() {
        let command = requested!
        DispatchQueue.main.async { [self] in
            if failingReads.contains(command) {
                queue.didRead(nil, error: Failure())
            } else {
                queue.didRead(Data(values[command]!), error: nil)
            }
        }
    }

    func disconnect() {
        disconnects += 1
        speaker.detach()
    }

    func sync() async throws {
        queue.startSync()
        try await until { speaker.isReady }
    }

    func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard .now < deadline else { throw Timeout() }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    struct Timeout: Error {}
}

@MainActor
@Suite("Command queue")
struct CommandQueueTests {
    private let port = FakePort(SpeakerState(volume: 80, locate: false, sound: .withSubwoofer(crossover: 100)))
    private var speaker: Speaker { port.speaker }

    @Test func syncReadsTheSpeakerState() async throws {
        try await port.sync()
        #expect(speaker.state?.volume == 80)
        #expect(speaker.state?.sound.subwooferCrossover == 100)
    }

    @Test func editsAreWritten() async throws {
        try await port.sync()
        speaker.update { $0.volume = 40 }
        try await port.until { speaker.pendingCommands == 0 }
        #expect(port.values[.volume] == [40, 0])
    }

    @Test func aFailedWriteShowsTheValueTheSpeakerKept() async throws {
        try await port.sync()
        port.failingWrites = [.volume]
        speaker.update { $0.volume = 40 }
        try await port.until { speaker.pendingCommands == 0 }
        #expect(speaker.state?.volume == 80)
        #expect(speaker.lastError != nil)
    }

    @Test func theErrorClearsOnceWritesWorkAgain() async throws {
        try await port.sync()
        port.failingWrites = [.volume]
        speaker.update { $0.volume = 40 }
        try await port.until { speaker.pendingCommands == 0 }
        port.failingWrites = []
        speaker.update { $0.volume = 30 }
        try await port.until { speaker.pendingCommands == 0 }
        #expect(port.values[.volume] == [30, 0])
        #expect(speaker.lastError == nil)
    }

    @Test func aFailedReadReconnectsInsteadOfInventingValues() async throws {
        port.failingReads = [.volume]
        port.queue.startSync()
        try await port.until { port.disconnects == 1 }
        #expect(speaker.state == nil)
        #expect(!speaker.isReady)
    }

    @Test func aModeChangedDuringSyncIsKept() async throws {
        port.queue.startSync()
        let modeRead = Command.syncReadOrder.firstIndex(of: .mode)! + 1
        try await port.until { port.sendTimes.count > modeRead }
        port.queue.didNotify(StateNotification(Data([0, 0, 7, 0, Command.mode.rawValue, 2, 0, 0, 0, 0]))!)
        try await port.until { speaker.isReady }
        #expect(speaker.state?.sound.mode == .sub)
    }

    @Test func aLateNotificationDoesNotUndoAnEditBeingSent() async throws {
        try await port.sync()
        speaker.update { $0.sound.mode = .sub }
        speaker.update { $0.sound.mode = .speech }
        port.queue.didNotify(StateNotification(Data([0, 0, 7, 0, Command.mode.rawValue, 2, 0, 0, 0, 0]))!)
        #expect(speaker.state?.sound.mode == .speech)
        try await port.until { speaker.pendingCommands == 0 }
        #expect(port.values[.mode] == [3, 0])
    }

    @Test func commandsKeepTheirSpacing() async throws {
        try await port.sync()
        // Edits made while the queue is resting, as when dragging a slider.
        var volume = 40
        for _ in 0..<40 {
            volume += 1
            speaker.update { $0.volume = volume }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await port.until { speaker.pendingCommands == 0 }
        let sends = port.sendTimes.dropFirst(Command.syncReadOrder.count + 1)
        let answers = port.answerTimes.dropFirst(Command.syncReadOrder.count)
        let shortest = zip(answers, sends).map { $0.duration(to: $1) }.min()!
        #expect(shortest >= .seconds(AppConfig.BLE.commandSpacingSeconds))
        #expect(port.values[.volume] == [UInt8(volume), 0])
    }

    @Test func aDisconnectedSpeakerShowsNoValues() async throws {
        try await port.sync()
        speaker.detach()
        #expect(speaker.state == nil)
    }
}
