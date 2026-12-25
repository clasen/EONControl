import EONKit
import Foundation
import os

/// The connected speaker as the command queue sees it.
@MainActor
protocol SpeakerPort: AnyObject {
    func send(_ packet: Data)
    /// Asks for the answer to the last read request.
    func readResponse()
    func disconnect()
}

/// Reads the full state of a connected speaker, then sends queued commands one at a time, each waiting
/// for the write response. A speaker that cannot be read is disconnected, so it reconnects and syncs again.
@MainActor
final class CommandQueue {
    enum Operation: Equatable {
        case write(Command, [UInt8])
        case read(Command)
    }

    private static let log = Logger(subsystem: "app.eoncontrol", category: "queue")

    private weak var port: SpeakerPort?
    private weak var speaker: Speaker?
    private var encoder = PacketEncoder()
    private var queue: [Operation] = []
    private var inFlight: Operation?
    private var isResting = false
    private var syncState: SpeakerState?

    init(port: SpeakerPort, speaker: Speaker) {
        self.port = port
        self.speaker = speaker
        speaker.attach(self)
    }

    func startSync() {
        syncState = SpeakerState(volume: 0, locate: false, sound: .factory)
        for command in Command.syncReadOrder { enqueue(.read(command)) }
    }

    func enqueue(_ op: Operation) {
        if case .write(let command, _) = op,
           let index = queue.firstIndex(where: { if case .write(command, _) = $0 { true } else { false } }) {
            queue[index] = op
        } else {
            queue.append(op)
        }
        reportQueue()
        pump()
    }

    func didWrite(error: Error?) {
        guard let op = inFlight else { return }
        switch (op, error) {
        case (.write, nil):
            speaker?.lastError = nil
            finish()
        case (.read, nil):
            port?.readResponse()
        case (.write(let command, _), let error?):
            fail("Write failed: \(error.localizedDescription)")
            if !hasQueuedWrite(command) { queue.append(.read(command)) }
            finish()
        case (.read, let error?):
            readFailed(error)
        }
    }

    func didRead(_ value: Data?, error: Error?) {
        guard case .read(let command) = inFlight else { return }
        guard error == nil, let value, !value.isEmpty else {
            readFailed(error)
            return
        }
        apply(value, for: command)
        finish()
    }

    func didNotify(_ notification: StateNotification) {
        guard !isWriting(notification.command) else { return }
        apply(notification.value, for: notification.command)
    }

    private func apply(_ value: Data, for command: Command) {
        if syncState != nil {
            syncState?.apply(response: value, for: command)
        } else {
            speaker?.state?.apply(response: value, for: command)
        }
    }

    private func isWriting(_ command: Command) -> Bool {
        if case .write(command, _) = inFlight { true } else { hasQueuedWrite(command) }
    }

    private func hasQueuedWrite(_ command: Command) -> Bool {
        queue.contains { if case .write(command, _) = $0 { true } else { false } }
    }

    private func pump() {
        guard inFlight == nil, !isResting, !queue.isEmpty else { return }
        let op = queue.removeFirst()
        inFlight = op
        switch op {
        case .write(let command, let payload): port?.send(encoder.packet(command, payload))
        case .read(let command): port?.send(encoder.readRequest(command))
        }
    }

    private func finish() {
        inFlight = nil
        isResting = true
        reportQueue()
        if queue.isEmpty, let synced = syncState {
            syncState = nil
            speaker?.linkDidFinishSync(synced)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + AppConfig.BLE.commandSpacingSeconds) { [weak self] in
            self?.isResting = false
            self?.pump()
        }
    }

    private func reportQueue() {
        speaker?.linkDidChangeQueue(count: queue.count + (inFlight == nil ? 0 : 1))
    }

    private func readFailed(_ error: Error?) {
        fail("Read failed: \(error?.localizedDescription ?? "empty answer")")
        port?.disconnect()
    }

    private func fail(_ message: String) {
        Self.log.error("\(message, privacy: .public)")
        speaker?.lastError = message
    }
}
