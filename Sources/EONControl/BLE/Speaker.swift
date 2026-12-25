import CoreBluetooth
import EONKit
import Foundation
import Observation
import os

enum ConnectionPhase: Equatable {
    case waiting, connecting, syncing, ready
}

/// One EON speaker: its last known state and the queue of commands that keeps the device in step with it.
@MainActor
@Observable
final class Speaker: Identifiable {
    let id: UUID
    var name: String
    var phase: ConnectionPhase = .waiting
    var state: SpeakerState?
    var lastError: String?
    private(set) var pendingCommands = 0

    @ObservationIgnored private var queue: CommandQueue?

    init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }

    var isReady: Bool { phase == .ready && state != nil }

    /// Applies an edit locally and sends only the commands whose payload changed.
    func update(_ edit: (inout SpeakerState) -> Void) {
        guard isReady, let old = state else { return }
        var next = old
        edit(&next)
        guard next != old else { return }
        state = next
        for (command, payload) in next.changes(from: old) {
            queue?.enqueue(.write(command, payload))
        }
    }

    func attach(_ queue: CommandQueue) {
        self.queue = queue
        phase = .syncing
        state = nil
    }

    func detach() {
        queue = nil
        phase = .waiting
        state = nil
        pendingCommands = 0
    }

    func linkDidFinishSync(_ synced: SpeakerState) {
        state = synced
        phase = .ready
    }

    func linkDidChangeQueue(count: Int) {
        pendingCommands = count
    }
}

/// Connects one peripheral's control service to its command queue.
@MainActor
final class SpeakerLink: NSObject {
    private static let log = Logger(subsystem: "app.eoncontrol", category: "link")

    private let peripheral: CBPeripheral
    private let cancelConnection: () -> Void
    private weak var speaker: Speaker?
    private var queue: CommandQueue?
    private var writeChar: CBCharacteristic?
    private var responseChar: CBCharacteristic?

    init(peripheral: CBPeripheral, speaker: Speaker, cancelConnection: @escaping () -> Void) {
        self.peripheral = peripheral
        self.speaker = speaker
        self.cancelConnection = cancelConnection
        super.init()
        queue = CommandQueue(port: self, speaker: speaker)
        peripheral.delegate = self
        peripheral.discoverServices([CBUUID(string: GATT.service)])
    }

    private func fail(_ message: String) {
        Self.log.error("\(self.peripheral.identifier, privacy: .public): \(message, privacy: .public)")
        speaker?.lastError = message
    }
}

extension SpeakerLink: SpeakerPort {
    func send(_ packet: Data) {
        guard let writeChar else { preconditionFailure("Command sent before the characteristics were found") }
        peripheral.writeValue(packet, for: writeChar, type: .withResponse)
    }

    func readResponse() {
        guard let responseChar else { preconditionFailure("Read without response characteristic") }
        peripheral.readValue(for: responseChar)
    }

    func disconnect() { cancelConnection() }
}

extension SpeakerLink: @MainActor CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: GATT.service) }) else {
            fail("Control service not found")
            return
        }
        peripheral.discoverCharacteristics(
            [GATT.write, GATT.notify, GATT.response].map { CBUUID(string: $0) }, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case CBUUID(string: GATT.write): writeChar = c
            case CBUUID(string: GATT.response): responseChar = c
            case CBUUID(string: GATT.notify): peripheral.setNotifyValue(true, for: c)
            default: break
            }
        }
        guard writeChar != nil, responseChar != nil else {
            fail("Control characteristics not found")
            return
        }
        queue?.startSync()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        queue?.didWrite(error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        switch characteristic.uuid {
        case CBUUID(string: GATT.notify):
            if let note = characteristic.value.flatMap(StateNotification.init) { queue?.didNotify(note) }
        case CBUUID(string: GATT.response):
            queue?.didRead(characteristic.value, error: error)
        default:
            break
        }
    }
}
