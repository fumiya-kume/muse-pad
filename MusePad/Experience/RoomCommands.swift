#if os(iOS)
import Foundation

@MainActor enum DisplayCommands {
    static func install(in bus: RoomBus) {
        let start = ContinuousClock.now
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        bus.register(RoomCommand("muserooms.health", "Read MusePad session uptime and current wake-listening state.",
                                 timeoutMS: 10_000) { [weak bus] _ in
            guard let bus else { throw RoomFailure("Service unavailable") }
            let duration = start.duration(to: .now).components
            return [
                "sdk_version": "MusePad " + version, "uptime_seconds": max(0, Int(duration.seconds)),
                "wake_word_enabled": bus.media.wakeEnabled, "wake_listening_active": bus.media.wakeListening
            ]
        })
        bus.register(RoomCommand("muserooms.guide", "Read a feature guide with current iPad capabilities and limits.",
                                 required: ["topic": .init(.string, "scene, widgets, notices, browser, phone or wakeword")],
                                 timeoutMS: 10_000) { [weak bus] params in
            guard let topic = params["topic"] as? String,
                  ["scene", "widgets", "notices", "browser", "phone", "wakeword"].contains(topic) else {
                throw RoomFailure("Unknown guide topic")
            }
            let fallback = cabinText("This iPad has no active provider for that feature. Check Settings for supported options.",
                                     "このiPadでは現在この機能を利用できません。設定から対応状況を確認してください。",
                                     "这台 iPad 上没有可提供此功能的服务。请在设置中查看支持的选项。", "這部 iPad 上沒有可提供此功能的服務。請在設定中檢視支援的選項。")
            return ["topic": topic, "guide": bus?.guides[topic] ?? fallback]
        })
        bus.register(RoomCommand("display.set_brightness", "Adjust foreground iPad brightness with the owner's permission.",
                                 required: ["percent": .init(.integer, "Whole percentage from 0 through 100")],
                                 timeoutMS: 10_000) { [weak bus] request in
            let requested = try CabinPercentage.parse(request["percent"])
            guard let bus, bus.conditions.foreground, let apply = bus.setBrightness else {
                throw RoomFailure("Display unavailable")
            }
            let actual = try apply(requested)
            return ["percent": requested, "level": CabinPercentage.level(actual)]
        })
    }
}
#endif
