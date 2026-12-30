#if os(iOS)
import Foundation

/// A spoken request may outlast its short-lived audio connection. Bind it to
/// the selected conversation and the grants in effect before its first step,
/// including revisions for choices which were changed and then restored.
struct ShortcutRequestScope: Equatable {
    let music: MusicRequestScope
    let owner: String?
    let volume, brightness, wake, listening: UInt64

    @MainActor init(_ media: MuseMedia) {
        music = media.music.scope(media)
        owner = media.owner
        volume = media.revisions.volume
        brightness = media.bus?.brightnessPermissionRevision ?? 0
        wake = media.revisions.wake
        listening = media.revisions.invitation
    }
}

extension MuseMedia {
    func registerCommands() {
        guard let bus else { return }
        registerSounds()
        music.registerCommands()
        registerTrainingCommands()
        bus.register(mediaCommand("audio.set_volume", "Change MusePad output only, with owner permission.",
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
        bus.register(mediaCommand("quick.list", "Read enabled state and saved shortcut steps.") { [weak self] _ in
            guard let self else { throw RoomFailure("Shortcuts unavailable.") }
            try self.authorizedCommand()
            return ["enabled": self.choices.shortcuts.enabled,
                    "actions": self.choices.shortcuts.saved.map(\.object)]
        })
        bus.register(mediaCommand("quick.add", "Save one phrase and up to five ordered local actions.",
                                 required: ["phrase": .init(.string, "Up to 24 characters"),
                                            "steps": .init(.array, "Ordered command and params objects")]) {
            [weak self] data in
            guard let self, let bus = self.bus, let phrase = data["phrase"] as? String,
                  let steps = data["steps"] as? [[String: Any]] else { throw RoomFailure("Invalid shortcut.") }
            try self.authorizedCommand()
            var copy = self.choices
            let entry = try copy.shortcuts.register(phrase, rules: steps, widgets: Set(bus.widgets.map(\.name)),
                                                    widget: self.widgetForPhrase)
            guard self.save(copy) else { throw RoomFailure("Cannot save the shortcut.") }
            return ["saved": entry.phrase, "steps": entry.steps.count, "enabled": copy.shortcuts.enabled]
        })
        bus.register(mediaCommand("quick.remove", "Delete one saved phrase.",
                                 required: ["phrase": .init(.string, "Saved phrase")]) { [weak self] data in
            guard let self, let phrase = data["phrase"] as? String else { throw RoomFailure("Invalid shortcut.") }
            try self.authorizedCommand()
            var copy = self.choices
            let removed = try copy.shortcuts.remove(phrase, widget: self.widgetForPhrase)
            guard self.save(copy) else { throw RoomFailure("Cannot remove the shortcut.") }
            return ["removed": removed]
        })
    }

    func authorizedCommand() throws {
        guard hasCurrentOwner, bus?.link.status == .ready, conditions.linked, conditions.ready,
              conditions.foreground, !damaged, !Task.isCancelled else {
            throw RoomFailure("Paired session unavailable.")
        }
    }

    func applyGain(_ percent: Int, feedback: Bool) {
        guard let bus else { return }
        volume = max(0, min(100, percent))
        device.gain = Float(volume) / 100
        UserDefaults.standard.set(volume, forKey: "voice.gain")
        if volume == 0 {
            bus.linkAudio.stopSpeech()
            if let call { flush(call) }
            if sound != nil { cancelSound(error: RoomFailure("Audio muted.")) }
            stopReply()
            device.stopEffect()
        }
        if feedback {
            bus.notify(cabinText("MusePad volume \(volume)%", "MusePad の音量 \(volume)%",
                 "MusePad 音量 \(volume)%", "MusePad 音量 \(volume)%"))
        }
    }

    func cancelGainRequest() {
        gainRequest?.cancel()
        gainRequest = nil
    }

    func allowGain(_ granted: Bool) {
        cancelGainRequest()
        if !granted { edit { $0.allowVolume = false }; return }
        guard hasCurrentOwner, conditions.foreground, conditions.modal, conditions.authorized else { return }
        let id = generation
        gainRequest = Task { @MainActor [weak self] in
            defer { if !Task.isCancelled { self?.gainRequest = nil } }
            guard !Task.isCancelled, let authorize = self?.bus?.authorizeOwner, await authorize(),
                  !Task.isCancelled, let self, self.generation == id, self.hasCurrentOwner,
                  self.conditions.foreground, self.conditions.modal, self.conditions.authorized else { return }
            self.edit { $0.allowVolume = true }
        }
    }

    func widgetForPhrase(_ name: String) -> String? {
        guard let bus else { return nil }
        let widgets = bus.widgets
        if name.isEmpty { return bus.resolveWidget?("") ?? widgets.last?.name }
        // Resolve the owner's exact words before names or topic clues.
        // Return a disabled explicit match as-is so it cannot select a substitute.
        if let alias = widgets.last(where: { $0.words.contains { SpokenText.key($0) == name } }) {
            return alias.name
        }
        if let actual = bus.resolveWidget?(name), widgets.contains(where: { $0.name == actual }) { return actual }
        if let explicit = widgets.last(where: { SpokenText.key($0.name) == name }) { return explicit.name }
        let topics: [[String]] = [
            ["天気", "天気予報", "weather", "forecast", "天气", "天氣", "天气预报", "天氣預報"], ["にゅーす", "news", "新闻", "新聞"],
            ["かれんだー", "予定", "すけじゅーる", "calendar", "schedule", "日历", "日曆", "行程", "行事曆"],
            ["時計", "時刻", "clock", "time", "时钟", "時鐘", "时间", "時間"], ["株価", "株", "stocks", "stock", "股票", "股价", "股價"],
            ["為替", "為替れーと", "exchange", "exchangerate", "exchangerates", "currency", "汇率", "匯率"], ["電車", "電車の時間", "train", "trains", "transit", "列车", "列車", "火车", "火車", "交通"],
            ["ごみ", "ごみの日", "りさいくる", "trash", "garbage", "recycling", "垃圾", "回收"],
            ["献立", "れしぴ", "めにゅー", "menu", "menus", "recipe", "recipes", "食谱", "食譜", "菜单", "菜單"],
            ["めも", "やること", "notes", "memo", "todo", "todolist", "todolists", "备忘录", "備忘錄", "笔记", "筆記", "待办", "待辦"]
        ]
        guard let matches = topics.first(where: { $0.contains(name) }) else { return nil }
        return widgets.last(where: { entry in
            guard !choices.shortcuts.disabledWidgets.contains(entry.name) else { return false }
            let title = SpokenText.normalized(entry.name)
            let words = title.split { !$0.isLetter && !$0.isNumber }
            return matches.contains { clue in
                // Keep English clues whole. "Training" and "Sometimes"
                // provide no evidence for a train or clock request.
                if clue == "todolist" || clue == "todolists" {
                    let list = clue == "todolist" ? "list" : "lists"
                    if words.indices.contains(where: { i in
                        i + 2 < words.count && words[i] == "to" && words[i + 1] == "do" && words[i + 2] == list[...]
                    }) { return true }
                }
                if clue.allSatisfy(\.isASCII) || clue.count == 1 {
                    return words.contains(clue[...])
                }
                // Kana and Han compounds commonly have no spaces.
                return title.contains(clue)
            }
        })?.name
    }

    private func sameShortcutDestination(_ live: LiveAudioCall) -> Bool {
        guard let bus else { return false }
        let link = bus.link
        return live === call && live.shortcutDestination == bus.shortcutDestinationRevision &&
            link.selection == live.chat && link.selectionID == live.thread &&
            link.chatGeneration == live.chatGeneration && link.chatStorage == .ready && !link.suspended &&
            (link.activeChat == nil || (link.activeChat == live.chat && link.activeChatID == live.thread))
    }

    func tryShortcut(_ phrase: String, live: LiveAudioCall?,
                     wakeAllowed: (@MainActor () -> Bool)? = nil) -> Bool {
        guard let bus else { return false }
        let request = ShortcutRequestScope(self)
        if let live {
            guard sameShortcutDestination(live), live.actionScope == nil || live.actionScope == request else {
                live.allowShortcuts = false
                live.intentUntil = nil
                live.remoteSuccess = ExecutedShortcuts()
                return false
            }
        }
        guard let (steps, saved) = choices.shortcuts.resolveShortcut(phrase, widget: widgetForPhrase), !steps.isEmpty,
              canCall, pendingAction == nil else { return false }
        var remaining = live?.remoteSuccess.remaining(steps, now: now) ?? steps
        if remaining.isEmpty {
            if live != nil { finishCall(cue: false, preserve: true) }
            return true
        }
        // Disabled or missing built-ins remain conversation. A saved sequence
        // revalidates each individual step at the point where it is performed.
        if !saved, let first = remaining.first {
            if first.action.transport && !music.canControl { return false }
            if first.action == .queue && (!music.canList || !music.authorized ||
                !MusicDeck.Origin.shortcut.allowsQueue(control: choices.controlMusic, share: choices.shareMusic)) {
                return false
            }
            if [.volume, .louder, .quieter].contains(first.action) && !choices.allowVolume { return false }
            if first.name == "music_player" && bus.player == nil &&
                !bus.widgets.contains(where: { $0.name == "music_player" }) { return false }
        }
        // A one-breath wake has no call phase. Reveal the room only after
        // resolving a usable shortcut and before asking it to show a card.
        if let wakeAllowed {
            guard bus.revealWakeRequest(.shortcut), wakeAllowed() else { return true }
        }
        guard request == ShortcutRequestScope(self) else { return false }
        // Immediate settings and display steps check current permissions and
        // return actual success while the temporary call can still continue.
        if let first = remaining.first, !first.action.transport {
            do { try runImmediate(first) }
            catch {
                live?.allowShortcuts = false
                live?.intentUntil = nil
                if saved {
                    bus.notify(cabinText("Shortcut unavailable. Check access and display settings.",
                                         "操作できません。アクセス権と表示設定を確認してください。",
                 "快捷操作不可用。请检查权限和显示设置。", "快捷操作無法使用。請檢查權限和顯示設定。"))
                }
                return false
            }
            remaining.removeFirst()
        }
        if live != nil { finishCall(cue: false, preserve: true) }
        if remaining.isEmpty { return true }
        // Closing the connection can synchronously publish another chat.
        // Never take a fresh snapshot on the new side of that transition.
        guard request == ShortcutRequestScope(self), call == nil else { return true }
        pendingAction = Task { @MainActor [weak self] in
            guard let self, let action = self.pendingAction else { return }
            if Task.isCancelled {
                // A new call may already have replaced the canceled task.
                if action.isCancelled { self.pendingAction = nil }
                return
            }
            defer { if self.pendingAction == action { self.pendingAction = nil } }
            let active: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                return ShortcutRequestScope(self) == request && self.canCall && self.call == nil &&
                    self.pendingAction == action && !action.isCancelled && self.choices.shortcuts.enabled &&
                    wakeAllowed?() != false
            }
            for step in remaining {
                guard active() else { return }
                do { try await self.run(step, active: active) }
                catch {
                    if active() {
                        self.bus?.notify(cabinText("Shortcut stopped. Review the action and permissions.",
                                                  "ショートカットを停止しました。操作と権限を確認してください。",
                 "快捷操作已停止。请检查操作和权限。", "快捷操作已停止。請檢查操作和權限。"))
                    }
                    return
                }
            }
        }
        return true
    }

    private func run(_ step: QuickStep, active: @escaping @MainActor () -> Bool) async throws {
        let unavailable = RoomFailure("Shortcut unavailable.")
        switch step.action {
        case .play, .pause, .next, .previous, .restart:
            let result = try await music.perform(step.action.rawValue, input: [:], origin: .shortcut, active: active)
            if result["available"] as? Bool == false { throw unavailable }
        default: try runImmediate(step)
        }
    }

    private func runImmediate(_ step: QuickStep) throws {
        let unavailable = RoomFailure("Shortcut unavailable.")
        guard let bus else { throw unavailable }
        switch step.action {
        case .volume, .louder, .quieter:
            guard choices.allowVolume else { throw unavailable }
            let target = step.percent ?? step.action.level(current: volume, small: step.small ?? false)
            applyGain(target, feedback: true)
        case .brightness, .brighter, .dimmer:
            guard let change = bus.setBrightness else { throw unavailable }
            let target = step.percent ?? step.action.level(current: bus.brightnessPercent(), small: step.small ?? false)
            _ = try change(target)
        case .queue:
            let result = try music.presentQueue(origin: .shortcut)
            guard result["result"] as? String == "shown" else { throw unavailable }
        case .show:
            guard let name = step.name else { throw unavailable }
            let seconds = min(43_200, max(5, step.seconds ?? 60))
            if let item = bus.widgets.first(where: { $0.name == name }) {
                guard bus.showWidget(item.id, seconds) else { throw unavailable }
            } else if name == "music_player", bus.player != nil {
                guard bus.requestMusic(seconds) else { throw unavailable }
            } else { throw unavailable }
        case .hide:
            guard bus.hideWidget() else { throw unavailable }
        default: throw unavailable
        }
    }

    private func acceptsRemoteAction(_ run: LiveAudioCall) -> Bool {
        // Link can accept the opening turn before either a speech-start
        // event or the caption. Pending work alone is not an accepted turn.
        let beforeCaption = run.openingUtterance &&
            (run.speechStarts == 1 || run.firstAcceptedAtStart == 0)
        return sameShortcutDestination(run) && run.origin == .wake && !run.video && !run.voiced &&
        run.drainUntil == nil && !run.privacyHeld && bus?.trainingVisible == false &&
        bus?.spokenPromptID == nil && run.spokenPromptAtStart == nil &&
        choices.shortcuts.enabled && (run.allowShortcuts || run.intentUntil != nil) &&
        run.speechStarts <= 1 && (beforeCaption || run.transcriptIDs.count == 1) &&
        (run.actionScope == nil || run.actionScope == ShortcutRequestScope(self)) && canCall
    }

    func observeRemoteAction(_ name: String, input: RoomCommand.Object,
                             receiptTime: (@MainActor () -> Double)? = nil) -> ((RoomCommand.Object) -> Void)? {
        guard SpokenAction(rawValue: name) != nil || name == "media.play_item",
              let run = call, let owner, acceptsRemoteAction(run) else { return nil }
        let request = ShortcutRequestScope(self)
        return { [weak self, weak run] result in
            guard let self, let run, ShortcutRequestScope(self) == request, self.bus?.link.owner == owner,
                  self.acceptsRemoteAction(run),
                  let success = ShortcutCompletion(name, arguments: input, result: result) else { return }
            let time = receiptTime?() ?? self.now
            if let deadline = run.intentUntil {
                if (0...10).contains(deadline - time) { self.finishCall(cue: false, preserve: true) }
            } else {
                run.actionScope = request
                run.remoteSuccess.add(success, now: time)
            }
        }
    }
}
#endif
