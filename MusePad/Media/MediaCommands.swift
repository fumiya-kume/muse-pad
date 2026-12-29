#if os(iOS)
import Foundation

extension MuseMedia {
    func registerCommands() {
        registerSounds()
        music.registerCommands()
        bus.guides["wakeword"] = """
        MusePad listens only after opt-in and microphone permission, in the foreground. Tap to talk is independent.
        Hey Muse and custom text matching require available on-device Speech. They do not recognize a person.
        For offline practice, the owner chooses a 4–12 beat Japanese phrase in Conversation settings.
        Record five examples nearby and five at normal distance, then five ordinary phrases including a similar one.
        A separate silent trial must pass before the owner presses Use. Practice never leaves the iPad.
        Listening can be disabled or the profile deleted. Speech during a live conversation goes to the paired service.
        No authorized external trainer and matching feature model are installed. Do not collect or request training files.
        External enrollment would need verified equipment, separate consent to record 25 samples, send and change.
        """
        bus.register(RoomCommand("wakeword.status", "Describe the selected method without disclosing private local practice.") {
            [weak self] _ in
            guard let self else { throw RoomFailure("Listening settings unavailable.") }
            try self.authorizedCommand()
            let label: String
            switch self.choices.method {
            case .standard: label = "Hey Muse"
            case .text: label = self.choices.personalText
            case .practice: label = "Local practice"
            case .paused: label = "Unavailable"
            }
            return ["wake_word": label, "owners_voice_only": false, "learned": NSNull(),
                    "setup": "none", "setup_phrase": NSNull(), "recordings": 0]
        })
        bus.register(RoomCommand("audio.set_volume", "Change MusePad output only, with owner permission.",
                                 required: ["percent": .init(.integer, "0 to 100")]) { [weak self] inputs in
            guard let self else { throw RoomFailure("Output unavailable.") }
            try self.authorizedCommand()
            guard let percent = AudioInput.integer(inputs["percent"]), (0...100).contains(percent) else {
                throw RoomFailure("Use a whole percentage from 0 through 100.")
            }
            guard self.choices.allowVolume else { throw RoomFailure("Enable MusePad volume control in Settings.") }
            self.applyGain(percent, feedback: true)
            return ["percent": percent, "level": self.volume, "max_level": 100]
        })
        bus.register(RoomCommand("quick.list", "Read enabled state and saved shortcut steps.") { [weak self] _ in
            guard let self else { throw RoomFailure("Shortcuts unavailable.") }
            try self.authorizedCommand()
            return ["enabled": self.choices.shortcuts.enabled,
                    "actions": self.choices.shortcuts.saved.map(\.object)]
        })
        bus.register(RoomCommand("quick.add", "Save one phrase and up to five ordered local actions.",
                                 required: ["phrase": .init(.string, "Up to 24 characters"),
                                            "steps": .init(.array, "Ordered command and params objects")]) {
            [weak self] data in
            guard let self, let phrase = data["phrase"] as? String,
                  let steps = data["steps"] as? [[String: Any]] else { throw RoomFailure("Invalid shortcut.") }
            try self.authorizedCommand()
            var copy = self.choices
            let entry = try copy.shortcuts.register(phrase, rules: steps, widgets: Set(self.bus.widgets.map(\.name)))
            guard self.save(copy) else { throw RoomFailure("Cannot save the shortcut.") }
            return ["saved": entry.phrase, "steps": entry.steps.count, "enabled": copy.shortcuts.enabled]
        })
        bus.register(RoomCommand("quick.remove", "Delete one saved phrase.",
                                 required: ["phrase": .init(.string, "Saved phrase")]) { [weak self] data in
            guard let self, let phrase = data["phrase"] as? String else { throw RoomFailure("Invalid shortcut.") }
            try self.authorizedCommand()
            var copy = self.choices
            let removed = try copy.shortcuts.remove(phrase)
            guard self.save(copy) else { throw RoomFailure("Cannot remove the shortcut.") }
            return ["removed": removed]
        })
    }

    func authorizedCommand() throws {
        guard let owner, conditions.owner == owner, conditions.linked, conditions.ready,
              conditions.foreground, !damaged, !Task.isCancelled else {
            throw RoomFailure("Paired session unavailable.")
        }
    }

    func applyGain(_ percent: Int, feedback: Bool) {
        volume = max(0, min(100, percent))
        device.gain = Float(volume) / 100
        UserDefaults.standard.set(volume, forKey: "voice.gain")
        if volume == 0 {
            if sound != nil { cancelSound(error: RoomFailure("Audio muted.")) }
            stopReply()
            device.stopEffect()
        }
        if feedback {
            bus.notify(cabinText("MusePad volume \(volume)%", "MusePad の音量 \(volume)%"))
        }
    }

    func allowGain(_ granted: Bool) {
        if !granted { edit { $0.allowVolume = false }; return }
        let id = generation
        Task { @MainActor [weak self] in
            guard let self, await self.bus.authorizeOwner?() == true,
                  self.generation == id, self.conditions.foreground else { return }
            self.edit { $0.allowVolume = true }
        }
    }

    func widgetForPhrase(_ name: String) -> String? {
        let widgets = bus.widgets
        if name.isEmpty { return bus.resolveWidget?("") ?? widgets.last?.name }
        if let actual = bus.resolveWidget?(name), widgets.contains(where: { $0.name == actual }) { return actual }
        if let explicit = widgets.last(where: { SpokenText.key($0.name) == name }) { return explicit.name }
        let topics: [[String]] = [
            ["天気", "天気予報", "weather", "forecast"], ["にゅーす", "news"],
            ["かれんだー", "予定", "すけじゅーる", "calendar", "schedule"],
            ["時計", "時刻", "clock", "time"], ["株価", "株", "stocks", "stock"],
            ["為替", "為替れーと", "exchange", "currency"], ["電車", "電車の時間", "train", "transit"],
            ["ごみ", "ごみの日", "りさいくる", "trash", "garbage", "recycling"],
            ["献立", "れしぴ", "めにゅー", "menu", "recipe", "recipes"],
            ["めも", "やること", "notes", "memo", "todo"]
        ]
        guard let matches = topics.first(where: { $0.contains(name) }) else { return nil }
        return widgets.last(where: { entry in
            matches.contains { SpokenText.key(entry.name).contains($0) }
        })?.name
    }

    func tryShortcut(_ phrase: String, live: LiveAudioCall?) -> Bool {
        guard let steps = choices.shortcuts.match(phrase, widget: widgetForPhrase), !steps.isEmpty,
              canCall, pendingAction == nil else { return false }
        if let active = live, steps.contains(where: { active.remoteSuccess.contains($0.action.rawValue) }) {
            finishCall(cue: false, preserve: true)
            return true
        }
        // Disabled or missing built-ins remain conversation. A saved sequence
        // revalidates each individual step at the point where it is performed.
        let saved = choices.shortcuts.saved.contains { QuickBook.key($0.phrase) == QuickBook.key(phrase) }
        if !saved, let first = steps.first {
            if first.action.transport && !music.canControl { return false }
            if first.action == .queue && !music.canList { return false }
            if [.volume, .louder, .quieter].contains(first.action) && !choices.allowVolume { return false }
            if first.name == "music_player" && bus.player == nil &&
                !bus.widgets.contains(where: { $0.name == "music_player" }) { return false }
        }
        if live != nil { finishCall(cue: false, preserve: true) }
        let ticket = generation
        let owner = self.owner
        pendingAction = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.generation == ticket { self.pendingAction = nil } }
            for step in steps {
                guard self.generation == ticket, self.owner == owner, self.canCall, self.call == nil,
                      !Task.isCancelled, self.choices.shortcuts.enabled else { return }
                do { try await self.run(step) }
                catch {
                    if self.generation == ticket && !Task.isCancelled {
                        self.bus.notify(cabinText("Shortcut stopped. Review the action and permissions.",
                                                  "ショートカットを停止しました。操作と権限を確認してください。"))
                    }
                    return
                }
            }
        }
        return true
    }

    private func run(_ step: QuickStep) async throws {
        let unavailable = RoomFailure("Shortcut unavailable.")
        switch step.action {
        case .play, .pause, .next, .previous, .restart, .queue:
            let result = try await music.perform(step.action.rawValue, input: [:], origin: .shortcut)
            if result["available"] as? Bool == false { throw unavailable }
        case .volume, .louder, .quieter:
            guard choices.allowVolume else { throw unavailable }
            let target = step.percent ?? step.action.level(current: volume, small: step.small ?? false)
            applyGain(target, feedback: true)
        case .brightness, .brighter, .dimmer:
            guard let change = bus.setBrightness else { throw unavailable }
            let target = step.percent ?? step.action.level(current: bus.brightnessPercent(), small: step.small ?? false)
            _ = try change(target)
        case .show:
            guard let name = step.name else { throw unavailable }
            let seconds = min(43_200, max(5, step.seconds ?? 60))
            if let item = bus.widgets.first(where: { $0.name == name }) {
                guard bus.showWidget(item.id, seconds) else { throw unavailable }
            } else if name == "music_player", bus.player != nil {
                bus.spotlightMusic?(seconds)
            } else { throw unavailable }
        case .hide:
            guard bus.hideWidget() else { throw unavailable }
        }
    }

    func remoteAction(_ command: String) {
        guard let run = call, run.origin == .wake && !run.video && !run.voiced,
              choices.shortcuts.enabled, run.speechStarts <= 1 && run.transcriptIDs.count <= 1,
              SpokenAction(rawValue: command) != nil || command == "media.play_item" else { return }
        run.remoteSuccess.insert(command)
        if let deadline = run.intentUntil, now <= deadline {
            finishCall(cue: false, preserve: true)
        }
    }
}
#endif
