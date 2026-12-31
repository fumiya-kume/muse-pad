#if os(iOS)
import Foundation

@MainActor struct EnvironmentDisclosure {
    let result: RoomCommand.Object
    let valid: @MainActor () -> Bool
}

extension MusePhone {
    /// A local veto on speech. There is no access to approval callbacks
    /// or microphone controls, and no radio values leave this service.
    func prepareLocalAnnouncement() async -> RoomBus.AnnouncementCheck {
        let session = sessionRevision
        let owner = archive.owner
        let requireNear = archive.preferences.announcementsNearOnly == true
        let selected = archive.trust
        let revision = environment.revision
        let permitted: RoomBus.AnnouncementCheck = { [weak self] in
            guard let self, self.usable, !Task.isCancelled, self.device.foreground(),
                  self.sessionRevision == session, self.archive.owner == owner,
                  (self.archive.preferences.announcementsNearOnly == true) == requireNear else { return false }
            return !requireNear || (self.archive.trust?.identity == selected?.identity &&
                                    self.environment.revision == revision)
        }
        guard permitted(), requireNear else { return permitted }
        let link = environment.source.connection(selected)
        guard case .connected = link, let selected,
              let value = await environment.range(selected, allowed: permitted), value.close else {
            return { false }
        }
        let end = environment.source.instant().advanced(by: .seconds(30))
        return { [weak self] in
            guard let self, permitted(), self.environment.source.instant() < end else { return false }
            return self.environment.source.connection(selected) == link
        }
    }

    func readEnvironment(_ operation: PhoneOperation,
                         authorized: @escaping @MainActor () -> Bool) async throws -> EnvironmentDisclosure {
        let changed = RoomFailure("Measurement access changed. Do not repeat.")
        guard authorized() else { throw changed }
        let selected = archive.trust
        let revision = environment.revision
        let proximity = operation.readScope == .proximity
        let sensor = archive.lightSensor
        let selection = environment.meterRevision
        let readMeter = !proximity && sensor != nil && environment.source.meterAllowed()
        // Once an authorization or connection check fails, this response
        // stays retired, even if the same device becomes available again.
        var retired = false
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self, !retired, authorized(), self.environment.revision == revision else {
                retired = true
                return false
            }
            if proximity { return self.archive.trust?.identity == selected?.identity }
            guard selection == self.environment.meterRevision, self.archive.lightSensor == sensor,
                  !readMeter || self.environment.source.meterAllowed() else {
                retired = true
                return false
            }
            return true
        }
        switch operation {
        case .lightNow:
            var sample: MeterReading?
            if readMeter, let sensor {
                sample = try? await environment.source.measure(sensor, 8, current)
            }
            guard current(), !Task.isCancelled else { sample?.close(); throw changed }
            // A disconnect before assembly is a missing field. A
            // disconnect after assembly invalidates the queued response.
            if sample?.valid() == false { sample?.close(); sample = nil }
            let reading = sample
            let percent = environment.source.brightness()
            let deadline = environment.source.instant().advanced(by: .seconds(8))
            let value = EnvironmentEntry(time: environment.source.now(), lightLux: reading?.amount.lux,
                                         screen: percent, range: nil)
            return EnvironmentDisclosure(result: value.lightResult) { [weak self] in
                guard let self, current(), reading?.valid() != false,
                      self.environment.source.instant() < deadline, self.environment.source.brightness() == percent else {
                    retired = true
                    reading?.close()
                    return false
                }
                return true
            }
        case .nearby:
            let state = environment.source.connection(selected)
            guard let value = await environment.range(selected, allowed: current), current() else { throw changed }
            let end = environment.source.instant().advanced(by: .seconds(15))
            return EnvironmentDisclosure(result: value.result) { [weak self] in
                guard let self, current(), self.environment.source.instant() < end else { return false }
                return self.environment.source.connection(selected) == state
            }
        case .nearbyLog, .lightLog:
            let logging = archive.preferences.logging
            guard logging else { return EnvironmentDisclosure(result: ["logging": false], valid: current) }
            if proximity, selected != nil, environment.source.connection(selected) == .unavailable {
                throw changed
            }
            let date = environment.source.now()
            let history = archive.environment ?? EnvironmentHistory()
            let zone = TimeZone.current
            let rows = history.visible(at: date, proximity: proximity)
            let payload = history.result(at: date, logging: true, proximity: proximity, zone: zone,
                                         includeIlluminance: readMeter)
            return EnvironmentDisclosure(result: payload) { [weak self] in
                guard let self, current(), TimeZone.current == zone else { return false }
                if proximity, selected != nil, self.environment.source.connection(selected) == .unavailable {
                    return false
                }
                let historyNow = self.archive.environment ?? EnvironmentHistory()
                return historyNow.visible(at: self.environment.source.now(), proximity: proximity) == rows
            }
        default: throw RoomFailure("Unknown measurement.")
        }
    }
}
#endif
