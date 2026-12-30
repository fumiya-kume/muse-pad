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
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self, authorized(), self.environment.revision == revision else { return false }
            return !proximity || self.archive.trust?.identity == selected?.identity
        }
        switch operation {
        case .lightNow:
            let percent = environment.source.brightness()
            let value = EnvironmentEntry(time: environment.source.now(), screen: percent, range: nil)
            return EnvironmentDisclosure(result: value.lightResult) { [weak self] in
                guard let self, current() else { return false }
                return self.environment.source.brightness() == percent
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
            let payload = history.result(at: date, logging: true, proximity: proximity, zone: zone)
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
