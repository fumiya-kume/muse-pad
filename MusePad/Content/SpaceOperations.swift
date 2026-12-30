import Foundation

enum SpaceOperation: String, CaseIterable {
    case brief = "scene.brief"
    case background = "display.set_scene"
    case clear = "display.clear_scene"
    case add = "scene.add_action"
    case play = "scene.action"
    case inventory = "scene.list"
    case forget = "scene.remove_action"
    case pin = "display.card"
    case save = "widget.save"
    case refresh = "widget.save_data"
    case show = "widget.show"
    case hide = "widget.hide"
    case panels = "widget.list"
    case aliases = "widget.words"
    case delete = "widget.remove"
    case schedule = "notice.schedule"
    case notices = "notice.list"
    case cancel = "notice.remove"

    func command(run: @escaping RoomCommand.Handler) -> RoomCommand {
        protectedCommand { fields in RoomReply(try await run(fields)) }
    }

    func protectedCommand(prepare: @escaping RoomCommand.Prepare) -> RoomCommand {
        typealias Field = RoomCommand.Field
        let name = Field(.string, "1–32 ASCII letters, numbers, hyphens or underscores")
        let path = Field(.string, "File in the paired workspace")
        let words = Field(.array, "Up to five short spoken labels")
        let side = Field(.string, "left (default) or right")
        let size = Field(.string, "card (448x280 CSS pixels) or full (448x360)")
        var required = [String: Field]()
        var optional = [String: Field]()
        var budget = 30
        let description: String
        switch self {
        case .brief:
            description = "Read the design dimensions, placement and owner review process before making a room."
        case .background:
            description = "Install a 2:1 or 3:1 room panorama. Use PNG, JPEG or WebP up to 8 MiB, or a silent H.264 MP4 up to 24 MiB. A new day view retires the old night view."
            required = ["path": path]
            optional = ["time": Field(.string, "day (default) or night")]
            budget = 180
        case .clear:
            description = "Remove room backgrounds, preserving named actions."
            optional = ["time": Field(.string, "day, night or all (default)")]
        case .add:
            description = "Save a named H.264 panoramic movie, up to 24 MiB. Append -night for a night variant. Up to 16 actions."
            required = ["name": name, "path": path]
            budget = 180
        case .play:
            description = "Play one saved action once, then return to the current activity."
            required = ["name": name]
        case .inventory:
            description = "Read day and night availability and saved action names."
        case .forget:
            description = "Remove exactly one named movie variant."
            required = ["name": name]
        case .pin:
            description = "Pin a plain-text memo of up to 200 characters. Blank text clears the memo."
            required = ["text": Field(.string, "Plain text, including line breaks")]
        case .save:
            description = "Save a picture or isolated HTML or ZIP panel. Use local resources and ask for explicit host approval for any HTTPS data. Up to 12 widgets."
            required = ["name": name, "path": path]
            optional = ["side": side, "size": size, "words": words,
                        "from": Field(.string, "Daily start HH:MM, supplied with to"),
                        "to": Field(.string, "Daily end HH:MM, supplied with from"),
                        "hosts": Field(.array, "At most eight exact public host names")]
            budget = 120
        case .refresh:
            description = "Replace only data.json inside a saved ZIP. Supply a JSON object or array up to 256 KiB."
            required = ["name": name, "path": path]
            budget = 60
        case .show:
            description = "Temporarily show a saved widget or the available music_player. Default 10 minutes, or 30 seconds during a conversation."
            required = ["name": name]
            optional = ["seconds": Field(.integer, "5–600 seconds, takes priority"),
                        "minutes": Field(.integer, "1–720 minutes")]
        case .hide:
            description = "Dismiss a temporary widget or music spotlight and resume the normal display."
        case .panels:
            description = "List saved widgets with daily hours, CSS sizes, aliases and per-host permission status."
        case .aliases:
            description = "Replace the spoken labels on a saved widget. Use an empty array to remove them."
            required = ["name": name, "words": words]
        case .delete:
            description = "Delete a saved widget and its network decisions. Its notice stays separate."
            required = ["name": name]
        case .schedule:
            description = "Ask Muse for fresh information ten minutes before a local display time while MusePad is active. Up to eight notices."
            required = ["name": name, "time": Field(.string, "Local start HH:MM"),
                        "request": Field(.string, "What to prepare, 1–600 characters")]
            optional = ["until": Field(.string, "Local end HH:MM, three hours later by default"),
                        "days": Field(.string, "English weekdays, full or abbreviated, comma or space separated"),
                        "side": side, "size": size]
        case .notices:
            description = "List the owner's automatic widget preparation requests."
        case .cancel:
            description = "Cancel a preparation schedule without changing its widget."
            required = ["name": name]
        }
        return RoomCommand(protected: rawValue, description, required: required, optional: optional,
                           timeoutMS: budget * 1000, prepare: prepare)
    }
}

enum RoomDesign {
    static func dimensions(half: Bool) -> String { half ? "1024x512" : "2048x1024" }

    static func screen(half: Bool) -> String {
        let crop = half ? "682x512" : "1366x1024"
        return "\(dimensions(half: half)) panorama, center crop \(crop), swipe to pan left and right"
    }

    static func brief(half: Bool) -> String {
        func px(_ n: Int) -> Int { half ? Int((Double(n) / 2).rounded()) : n }
        return """
        MusePad room design · \(screen(half: half)).
        Draw a unified landscape in full color, at a stable 2:1 size. All positions are pixels from the upper left.
        At rest the visible region is x \(px(341))–\(half ? 853 : 1707), full height. Put Muse on x \(px(1024)), head near y \(px(92)), feet near y \(px(963)). Keep natural movement inside x \(px(830))–\(px(1218)). Keep face and body recognizable in a narrow center crop.
        Reserve upper left x \(px(341))–\(px(855)), y 0–\(px(260)) for time and date, upper right x \(px(1530))–\(px(1707)), y 0–\(px(170)) for settings, and y \(px(875))–\(px(1024)) for the lower controls. A pan puts Muse on the open half. Keep left x 0–\(px(740)) and right x \(px(1308))–\(px(2048)) quiet for glass panels, conversation and tall cards. Avoid detailed objects behind captions, especially in the lower half of narrow views.
        Agree on setting, mood, light, furniture and first actions. Explain cost and get agreement before every generation or remake. First review the empty interior, then review the current avatar and room painted as one scene. Keep both stills for the owner. Wait for approval of both before making movies. Leave all UI, writing, captions, labels and reflections of controls out.
        Use the same full-color reference for each shot. Begin with no more than six daytime clips, usually a seamless 5–10 second H.264 MP4 idle loop plus connect, listen, think, speak and sleep. Later batches of six or fewer may add music, incoming, actions or -night variants on request. A new day background retires the night background.
        Keep identity, scale, clothes, furniture, palette, horizon and camera fixed. Start and finish in a common neutral pose. Animate genuine centered movement with head and feet in frame. Avoid reversal, zooming stills, cutouts or extra figures.
        Inspect first, middle and last frames for alignment, body proportions and colors. Allow about 6% of subject height for measurement variation. Correct a slight constant offset across the entire shot only. Redesign visible mismatches with at most two retries, then explain deviations and identify the closest result. Never stretch playback. Review again after an avatar change.
        """
    }

    static let widgets = """
    Use display.card for a short pinned note. Use widget.save for a 448x280 CSS card, or size full for 448x360. Make short white text on transparent glass in a system font with Japanese support. The iPad draws edges and handles swipes. Avoid buttons, scrolling and multiple viewport declarations. Use a PNG, JPEG or WebP up to 4 MiB, UTF-8 HTML up to 2 MiB or ZIP up to 4 MiB with index.html and local files (100 entries, 12 MiB expanded). Fetch relative data.json and update via widget.save_data with a JSON object or array up to 256 KiB. Use from and to together for local hours. Add up to five short words for speech. Right-side scheduled panels leave active conversations alone. widget.show and widget.hide control temporary display. A user widget called music_player takes precedence over the native player.
    Default offline. Request up to eight exact hosts with hosts. Only after approval, use fetch with an HTTPS URL for a small public GET on port 443. No cookies, custom headers, redirects, private addresses, forms, remote scripts, nested pages or WebSockets. Prefer periodic data delivery from Muse. Check widget.list for permissions. The owner can revoke access or delete a panel in Settings.
    """

    static let notices = """
    Use notice.schedule for a recurring local display request with name, time, request and optionally until, days, side or size. Allow ten minutes for preparation. Exact timing needs MusePad open and active on this iPad. Up to eight notices are independent of saved widgets. For an automatic request use widget.save or widget.save_data with the matching name and window. Never ring, speak, reveal it early or send a chat reply. Use notice.list and notice.remove to manage requests. Removing a notice keeps its widget.
    """
}
