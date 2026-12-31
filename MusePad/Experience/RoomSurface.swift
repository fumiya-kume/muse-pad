#if os(iOS)
import SwiftUI
import UIKit

enum CabinPaint {
    static let pine = Color(red: 0.035, green: 0.205, blue: 0.195)
    static let action = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ?
            UIColor(red: 0.49, green: 0.86, blue: 0.76, alpha: 1) :
            UIColor(red: 0.01, green: 0.36, blue: 0.32, alpha: 1)
    })
    static let honey = Color(red: 1, green: 0.81, blue: 0.46)
    static let cream = Color(red: 1.0, green: 0.965, blue: 0.865)
}

extension View {
    func cabinGlass(radius: CGFloat = 30) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background {
            shape.fill(.thinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay(shape.fill(Color.black.opacity(0.23)))
                .overlay(shape.strokeBorder(.white.opacity(0.2), lineWidth: 1))
                .shadow(color: .black.opacity(0.2), radius: 20, y: 6)
        }
    }
}

struct CabinPill: ButtonStyle {
    var primary = true
    var warning = false
    var wrap = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .lineLimit(wrap ? nil : 2)
            .fixedSize(horizontal: false, vertical: wrap)
            .minimumScaleFactor(0.78)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 21)
            .frame(minHeight: 49)
            .foregroundStyle(primary && !warning ? CabinPaint.pine : .white)
            .background {
                if primary || warning {
                    Capsule().fill(warning ? Color(red: 0.76, green: 0.12, blue: 0.12) : CabinPaint.cream)
                } else {
                    Capsule().fill(.black.opacity(0.43))
                        .overlay(Capsule().strokeBorder(.white.opacity(0.42)))
                }
            }
            .opacity(configuration.isPressed ? 0.68 : 1)
            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
    }
}

struct CabinOrb: ButtonStyle {
    var size: CGFloat = 50
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size * 0.43, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(.black.opacity(configuration.isPressed ? 0.55 : 0.32)))
            .overlay(Circle().strokeBorder(.white.opacity(0.32)))
            .shadow(color: .black.opacity(0.16), radius: 4, y: 2)
            .contentShape(Circle())
    }
}

private struct CabinArt: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @Environment(\.accessibilityReduceMotion) var reduced
    var body: some View {
        GeometryReader { box in
            let size = box.size
            let pan = PanoramaFrame(width: size.width, height: size.height, panel: bus.panel)
            ZStack {
                if bus.media.video {
                    CabinPaint.pine
                    if let stream = bus.videoSurface { stream() }
                    else { ProgressView().tint(.white).accessibilityLabel(cabinText("Waiting for video", "映像を待っています",
                            "正在等待视频", "正在等待視訊")) }
                } else if bus.customScene, let scene = bus.scene {
                    scene(size, bus.panel, bus.conditions.phase, room.isNight)
                } else if room.local {
                    Image(room.isNight ? "Night" : "Day")
                        .resizable()
                        .interpolation(.high)
                        .frame(width: pan.width, height: pan.height)
                        .offset(x: pan.offsetX, y: pan.offsetY)
                        .id(room.isNight)
                        .transition(.opacity)
                } else {
                    accountAvatar(size: size, pan: pan)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .overlay {
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.35), location: 0),
                    .init(color: .clear, location: 0.26),
                    .init(color: .clear, location: 0.66),
                    .init(color: .black.opacity(0.42), location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .overlay {
                RadialGradient(colors: [.black.opacity(0.31), .clear], center: .topLeading,
                               startRadius: 0, endRadius: max(270, size.width * 0.49))
            }
            .animation(reduced ? nil : .easeInOut(duration: 0.4), value: bus.panel)
            .animation(reduced ? nil : .easeInOut(duration: 0.5), value: room.isNight)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func accountAvatar(size: CGSize, pan: PanoramaFrame) -> some View {
        LinearGradient(colors: [Color(white: 0.22), Color(white: 0.11)], startPoint: .top, endPoint: .bottom)
        let edge = min(size.width, size.height) * 0.41
        VStack(spacing: 16) {
            Group {
                if bus.link.verifiedMediaOwner != nil, let url = bus.link.avatar {
                    CabinPortrait(url: url).id(url)
                } else if let status = CabinAvatarBadge.visible(in: bus) {
                    CabinAvatarBadge(status: status)
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable().scaledToFit().foregroundStyle(CabinPaint.cream)
                }
            }
            .frame(width: edge, height: edge)
            .overlay {
                if bus.link.verifiedMediaOwner != nil, let clip = bus.link.avatarVideo {
                    ContentAvatarClip(url: clip, active: room.foreground && !bus.browserVisible && !reduced)
                        .id(bus.link.owner)
                }
            }.clipShape(Circle())
            .overlay(Circle().stroke(.white.opacity(0.3), lineWidth: 1.5))
            if bus.panel == .center && !room.restingCoverVisible {
                Text(cabinText("Ask Muse to design your room", "Museに部屋のデザインを頼んでみましょう", "请 Muse 帮你设计房间", "請 Muse 幫你設計房間"))
                    .font(.headline).multilineTextAlignment(.center).foregroundStyle(.white)
            }
        }
        .offset(x: pan.offsetX, y: pan.offsetY * 2.5)
    }
}

extension LinkAvatarSync.Phase {
    func caption(in language: CabinLanguage = .current) -> String {
        switch self {
        case .loading: return language.select("Loading image", "画像を読込中", "正在加载头像", "正在載入頭像")
        case .notSet: return language.select("No image yet", "画像未設定", "尚未设置头像", "尚未設定頭像")
        case .failed: return language.select("Load failed", "画像取得失敗", "头像加载失败", "頭像載入失敗")
        }
    }
}

/// Keep the clock and all controls outside the existing portrait area.
struct CabinAvatarBadge: View {
    let status: LinkAvatarSync.Phase
    @Environment(\.accessibilityReduceMotion) private var reduced

    @MainActor static func visible(in bus: RoomBus) -> LinkAvatarSync.Phase? {
        guard !bus.media.video, !bus.customScene || bus.scene == nil else { return nil }
        return bus.link.pendingAvatar
    }

    var body: some View {
        GeometryReader { box in
            let edge = min(box.size.width, box.size.height)
            let icon = min(50, edge * 0.24)
            VStack(spacing: 6) {
                Group {
                    if status == .loading && !reduced {
                        ProgressView().tint(CabinPaint.cream)
                    } else {
                        Image(systemName: status == .failed ? "exclamationmark.icloud" :
                                (status == .loading ? "hourglass" : "person.crop.circle"))
                            .resizable().scaledToFit().foregroundStyle(CabinPaint.cream)
                    }
                }
                .frame(width: icon, height: icon)
                if edge >= 112 {
                    Text(status.caption())
                        .font(.subheadline.weight(.medium)).dynamicTypeSize(...DynamicTypeSize.large)
                        .lineLimit(2).minimumScaleFactor(0.85).multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                }
            }
            .frame(width: edge * 0.78, height: edge * 0.72)
            .position(x: box.size.width / 2, y: box.size.height / 2)
        }
        .background(Circle().fill(.black.opacity(0.22)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.caption())
    }
}

private struct CabinPortrait: View {
    let url: URL
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                CabinAvatarBadge(status: failed ? .failed : .loading)
            }
        }
        .task(id: url) {
            let thumbnail = await RoomPictures.image(url, maximum: 1024, panorama: false)
            guard !Task.isCancelled else { return }
            image = thumbnail
            failed = thumbnail == nil
        }
    }
}

private struct CabinClock: View, Equatable {
    let date: Date
    let size: CGSize
    let narrow: Bool

    static func digitSize(_ size: CGSize, narrow: Bool) -> CGFloat {
        min(size.height * 0.155, size.width * (narrow ? 0.143 : 0.105), 158)
    }

    static func dateSize(_ digitSize: CGFloat) -> CGFloat { min(32, max(16, digitSize * 0.23)) }

    var body: some View {
        let digitSize = Self.digitSize(size, narrow: narrow)
        let time = CabinTime(date)
        let period = Text(time.period ?? "")
            .font(.system(size: max(13, digitSize * 0.22), weight: .semibold, design: .rounded))
            .tracking(0.5)
            .foregroundStyle(.white.opacity(0.9))
            .lineLimit(1)
            .layoutPriority(1)
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .lastTextBaseline, spacing: max(4, digitSize * 0.055)) {
                if time.prefix { period }
                Text(time.digits)
                    .font(.system(size: max(36, digitSize), weight: .light, design: .rounded))
                    .monospacedDigit()
                    .tracking(-1.4)
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)
                if time.period != nil && !time.prefix { period }
            }
            .accessibilityIdentifier("room.time")
            Text(date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                .font(.system(size: Self.dateSize(digitSize), weight: .medium, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .padding(.leading, max(1, digitSize * 0.035))
        }
        .frame(maxWidth: size.width * (narrow ? 0.62 : 0.36), alignment: .leading)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.42), radius: 8, y: 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(date.formatted(date: .complete, time: .shortened))
        .accessibilityIdentifier("room.clock")
    }
}

private struct DeferredConversationBar: View {
    let conversation: DeferredConversation

    var body: some View {
        HStack(spacing: 10) {
            Label(conversation.phase.title, systemImage: conversation.capturing ? "mic.fill" : "mic.slash")
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .accessibilityIdentifier("wake.status")
            if let remaining = conversation.countdown {
                Text(String(remaining))
                    .font(.title2.bold().monospacedDigit())
                    .foregroundStyle(CabinPaint.honey)
                    .fixedSize()
                    .accessibilityLabel(cabinText("Seconds until the call ends", "会話終了までの秒数", "通话结束前的剩余秒数", "通話結束前的剩餘秒數"))
                    .accessibilityValue(String(remaining))
                    .accessibilityIdentifier("wake.countdown")
            }
            Button(action: conversation.end) {
                Image(systemName: "phone.down.fill").font(.system(size: 22, weight: .semibold))
            }
            .buttonStyle(CabinPill(warning: true))
            .fixedSize()
            .layoutPriority(2)
            .accessibilityLabel(cabinText("End conversation", "会話を終了", "结束对话", "結束對話"))
            .accessibilityIdentifier("wake.end")
            .keyboardShortcut(.cancelAction)
        }
        .foregroundStyle(.white)
        .padding(.leading, 18)
        .padding(.trailing, 5)
        .padding(.vertical, 5)
        .cabinGlass(radius: 32)
    }
}

/// Preserve each button's full label and target. A compact proposal can stack
/// the pair even when the system font is at its default size.
struct RoomActionPair<Actions: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(spacing: 12) { actions() }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actions() }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 12) { actions() }
            }
        }
    }
}

struct RoomWelcomeActions: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus

    var body: some View {
        let begin = room.tourButtonAction
        let afterCall = bus.phoneBusy || bus.phoneCardVisible
        RoomActionPair {
            Button { room.present(.setup) } label: {
                Label(cabinText("Pair Muse", "Museと接続", "配对 Muse", "配對 Muse"), systemImage: "iphone.gen3.radiowaves.left.and.right")
            }
            .buttonStyle(CabinPill())
            .accessibilityIdentifier("room.pair")
            Button { begin?() } label: {
                Text(afterCall ? cabinText("Tour after the call", "通話後に体験できます", "通话后查看导览", "通話後查看導覽")
                               : cabinText("Take a tour", "試してみる", "查看导览", "查看導覽"))
            }
            .buttonStyle(CabinPill(primary: false))
            .disabled(begin == nil)
            .accessibilityIdentifier("room.tour")
        }
        .padding(.horizontal, 12)
    }
}

/// Bind each tap to the item rendered when it began. A change of status
/// cannot turn a tap on a track into an update or reconnect action.
enum RoomStandbyAction: Equatable {
    case track(String), updates

    @MainActor static func visible(in room: RoomController, releases: RoomReleases) -> Self? {
        let bus = room.bus
        guard room.registrationAvailable, room.resting == .awake, room.overlay == nil, !room.deciding,
              !room.rightOccupied, !room.inConversation, !bus.browserVisible, !bus.phoneBusy,
              room.attention == nil else { return nil }
        if bus.media.playing, bus.player != nil, let title = bus.media.playerTitle, !title.isEmpty,
           bus.selectedWidget != NativeCard.player { return .track(title) }
        guard releases.state == .newer, room.currentConditions().allowsReleaseTransition(on: bus) else {
            return nil
        }
        return .updates
    }

    @MainActor func tap(in room: RoomController, releases: RoomReleases) -> @MainActor () -> Void {
        let owner = room.bus.link.owner
        let session = room.accessSession
        return { [weak room, weak releases] in
            guard let room, let releases, room.bus.link.owner == owner, room.accessSession == session else { return }
            self.perform(in: room, releases: releases)
        }
    }

    @MainActor func perform(in room: RoomController, releases: RoomReleases) {
        guard room.foreground, self == Self.visible(in: room, releases: releases) else { return }
        room.userInput()
        switch self {
        case .track: room.bus.openPlayer?()
        case .updates: room.present(.updates)
        }
    }
}

/// Music docks just above the room controls. A lone timer uses the header.
struct RoomLiveStripLayout {
    let timer: Bool
    let title: String?
    let top: CGFloat
    let width: CGFloat
    let stacked: Bool
    let rowHeight: CGFloat
    var docked: Bool { title != nil }
    var height: CGFloat { stacked ? rowHeight * 2 + 8 : rowHeight }
    var timerWidth: CGFloat { title != nil && !stacked ? (width - 8) * 0.54 : width }

    @MainActor init?(room: RoomController, size: CGSize, compact: Bool, inset: CGFloat,
                     headerTop: CGFloat, settingsSize: CGFloat, bottom: CGFloat, largeText: Bool) {
        let bus = room.bus
        guard room.attention == nil, !bus.phoneBusy else { return nil }
        let timer = room.timer.started && !(bus.panel == .widgets && room.chosen == NativeCard.timer)
        let title: String?
        if case let .track(song) = RoomStandbyAction.visible(in: room, releases: room.releases) {
            title = song
        } else { title = nil }
        guard timer || title != nil else { return nil }

        let available = max(0, size.width - inset * 2)
        let besideClock = available - size.width * (compact ? 0.62 : 0.36) - 8
        let belowClock = besideClock < 138
        let digits = CabinClock.digitSize(size, narrow: compact)
        let clockHeight = ceil((max(36, digits) + CabinClock.dateSize(digits)) * 1.3) + 1
        let headerY = headerTop + (belowClock ? max(clockHeight, settingsSize) : settingsSize) + 8
        let width = belowClock ? available : besideClock
        let both = timer && title != nil
        let stacked = both && !belowClock && width < 400 && size.height >= 580
        let roomForRows = size.height - bottom - 300 - 8 - headerY
        let limit = stacked ? (roomForRows - 8) / 2 : roomForRows
        self.timer = timer
        self.title = title
        self.width = min(title == nil ? width : available, both && !stacked ? 530 : 290)
        self.stacked = stacked
        rowHeight = largeText ? min(70, max(44, floor(limit))) : 44
        let dockMargin = bus.panel == .center ? max(bottom, room.local && compact ? 180 : 112) : bottom
        let dockHeight = stacked ? rowHeight * 2 + 8 : rowHeight
        self.top = title == nil ? headerY : max(0, size.height - dockMargin - dockHeight)
    }
}

struct RoomLiveStrips: View {
    @EnvironmentObject var bus: RoomBus
    @EnvironmentObject var room: RoomController
    let layout: RoomLiveStripLayout

    var body: some View {
        let row = layout.stacked ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 8)) :
                                   AnyLayout(HStackLayout(spacing: 8))
        row {
            if layout.timer {
                TimerStrip()
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .dynamicTypeSize(...(layout.timerWidth < 180 || layout.rowHeight < 60 ?
                                         DynamicTypeSize.accessibility1 : .accessibility5))
                    .frame(maxWidth: layout.timerWidth, alignment: .trailing)
                    .frame(height: layout.rowHeight)
                    .layoutPriority(1)
            }
            if let title = layout.title {
                Button(action: RoomStandbyAction.track(title).tap(in: room, releases: room.releases)) {
                    HStack(spacing: 7) {
                        Image(systemName: "music.note").font(.system(size: 18, weight: .semibold))
                        Text(title).lineLimit(1).minimumScaleFactor(0.6)
                    }
                    .padding(.horizontal, 12)
                    .frame(minWidth: 44, minHeight: 44, maxHeight: layout.rowHeight)
                    .cabinGlass(radius: 23)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(cabinText("Open player", "プレーヤーを開く", "打开播放器", "開啟播放器") + " " + title)
                .accessibilityIdentifier("player.strip")
            }
        }
        .frame(width: layout.width, height: layout.height, alignment: .trailing)
    }
}

/// In a shallow window the pane occupies the header's row. Give Settings a
/// single home beside Close, including when the keyboard changes the proposal.
struct RoomPaneLayout {
    enum Settings: Equatable { case header, panel, hidden }
    let compact: Bool
    let short: Bool
    let inset: CGFloat
    let settings: Settings
    let settingsSize: CGFloat
    let headerTop: CGFloat
    let strips: RoomLiveStripLayout?
    let paneSize: CGSize
    let bottom: CGFloat
    let showClock: Bool
    let attentionTop: CGFloat?
    let secondaryFrame: CGRect?
    let sideBySide: Bool

    @MainActor init(size: CGSize, room: RoomController, largeText: Bool) {
        let compact = PanoramaFrame.isCompact(width: size.width, height: size.height)
        let short = size.height < 580
        let inset = min(52, max(16, size.width * 0.038))
        let deferred = room.deferredConversation != nil
        let settings: Settings
        if room.rightOccupied || deferred {
            settings = .hidden
        } else {
            settings = short && room.bus.panel != .center ? .panel : .header
        }
        let settingsSize: CGFloat = settings == .panel ? 44 : (compact ? 48 : 54)
        let headerTop = short ? 10 : min(size.height * 0.044, 45)
        let tall = (room.bus.panel == .chat && !room.rightWidget) || room.rightOccupied ||
            room.shownWidget?.full == true || largeText
        let reserved: CGFloat = deferred ? 84 : (room.rightOccupied || short ? 0 : 53)
        let margin = short ? 10 : max(18, size.height * 0.033)
        let ratio: CGFloat = compact ? (tall ? 0.55 : 0.48) : (tall ? 0.78 : 0.56)
        let extras = settings != .hidden ? RoomLiveStripLayout(
            room: room, size: size, compact: compact, inset: inset, headerTop: headerTop,
            settingsSize: settingsSize, bottom: reserved + margin, largeText: largeText
        ) : nil
        let strips = settings == .header || extras?.docked == true ? extras : nil
        let stripBottom = strips.flatMap { $0.docked ? nil : $0.top + $0.height } ?? 0
        let dockReserve = strips.flatMap { $0.docked ? size.height - $0.top + 8 : nil } ?? 0
        let bottom = max(reserved + margin, dockReserve)
        let digits = CabinClock.digitSize(size, narrow: compact)
        let clockHeight = ceil((max(36, digits) + CabinClock.dateSize(digits)) * 1.3) + 1
        let needsAttention = !room.rightOccupied && room.attention != nil
        let attentionY = settings == .header ? headerTop + max(settingsSize, clockHeight) + 8 : headerTop
        let headerBottom = max(headerTop + settingsSize, stripBottom)
        var clearance: CGFloat = settings == .header ? headerBottom + 8 : 10
        if needsAttention { clearance = max(clearance, attentionY + 52) }
        let secondary = room.rightOccupied && !room.bus.phoneCardVisible && room.bus.media.invitation == nil
            ? room.secondary : nil
        let stacked = compact && (size.height >= 580 || size.width < 600)
        sideBySide = secondary != nil && !stacked
        let sharedWidth = max(0, min(538, size.width * 0.447, (size.width - inset * 2 - 12) / 2))
        let width = compact && (secondary == nil || stacked) ? max(0, size.width - inset * 2) : sharedWidth
        if let item = secondary {
            let full = room.fullCard(item)
            if stacked {
                let desiredCard = size.height * (full ? 0.40 : 0.34)
                let minimumChat: CGFloat = short ? 192 : (largeText ? 290 : 254)
                let remaining = max(52, size.height - bottom - headerTop - minimumChat - 8)
                let card = room.compactSecondary ? min(desiredCard, remaining) : 52
                secondaryFrame = CGRect(x: inset, y: headerTop, width: width, height: card)
                clearance = headerTop + card + 8
            } else {
                let standard = max(310, min(size.height * (full ? 0.78 : 0.56), full ? 760 : 475))
                let card = min(max(0, size.height - bottom - 10), standard)
                secondaryFrame = CGRect(x: inset, y: size.height - bottom - card, width: width, height: card)
            }
        } else { secondaryFrame = nil }
        let usable = size.height - bottom - clearance
        let desired = max(310, min(size.height * ratio, tall ? 760 : 475))
        self.compact = compact
        self.short = short
        self.inset = inset
        self.settings = settings
        self.settingsSize = settingsSize
        self.headerTop = headerTop
        self.strips = strips
        self.bottom = bottom
        self.attentionTop = needsAttention ? attentionY : nil
        let height = max(100, min(usable, desired))
        showClock = settings == .header && (room.bus.panel == .center ||
            (room.shownWidget?.full != true && size.height - bottom - height >= headerTop + clockHeight + 4))
        paneSize = CGSize(width: width, height: height)
    }
}

/// Phone notes and short local messages share one space. It is recalculated
/// with the pane on every resize, including a keyboard or a change of text size.
struct RoomNoticeLayout {
    let banners: CGRect?
    let toast: CGRect?

    @MainActor init(size: CGSize, room: RoomController, largeText: Bool, bold: Bool) {
        let bus = room.bus
        let notes = !bus.phoneNoticeIDs.isEmpty
        let message = room.toast != nil
        guard (notes || message), !room.deciding, !bus.browserVisible, !bus.phoneCardVisible,
              bus.media.invitation == nil, room.overlay == nil else {
            banners = nil
            toast = nil
            return
        }
        if room.resting != .awake {
            // Phone owns display permission and the lifetime of each note.
            // Manual rest keeps the dark cover and its wake control beneath
            // the authorized stack. Never expose a room toast or start input.
            let width = min(400, size.width - 32)
            let reserve: CGFloat = largeText ? 200 : 124
            let height = min(390, size.height - 16 - reserve)
            if room.resting == .manual, room.foreground, bus.link.verifiedMediaOwner != nil,
               notes, !bus.phoneBusy, width >= 120, height >= 44 {
                banners = CGRect(x: 16, y: 16, width: width, height: height)
            } else { banners = nil }
            toast = nil
            return
        }
        let pane = RoomPaneLayout(size: size, room: room, largeText: largeText)
        let inset = pane.inset
        let side = bus.panel != .center || room.rightOccupied
        let paneTop = size.height - pane.bottom - pane.paneSize.height
        let gap: CGFloat = 8
        let wide = !pane.compact && side && pane.secondaryFrame == nil
        let above = pane.settings == .header ? pane.headerTop + pane.settingsSize + gap : 8
        let start = max(above, pane.attentionTop.map { $0 + 44 + gap } ?? 0)
        var top = start
        var bottom = size.height - (side ? pane.bottom : (room.local ? 172 : 115))
        if let strips = pane.strips {
            if strips.docked { bottom = min(bottom, strips.top - gap) }
            else { top = max(top, strips.top + strips.height + gap) }
        }
        var left = inset
        var right = size.width - inset
        if wide {
            // A shallow landscape widget moves all three buttons to the
            // upper right of the *left* column. Use its empty neighbour.
            if bus.panel == .widgets && !room.rightOccupied {
                if paneTop - top >= 152 { bottom = paneTop - gap }
                else { left += pane.paneSize.width + gap }
            } else { right -= pane.paneSize.width + gap }
        } else if let second = pane.secondaryFrame {
            // Keep the independent close button and the right-hand transcript
            // clear. In a stacked layout the caption controls sit below.
            left = second.minX
            right = second.maxX - 76
            top = max(top, second.minY)
            bottom = min(bottom - 76, max(second.maxY, top + 110))
        } else if side {
            let need: CGFloat = notes && message ? 106 : 58
            if paneTop - top >= need + gap {
                bottom = paneTop - gap
            } else if room.rightOccupied {
                right -= 76
                bottom -= 84
            } else {
                // Compact layouts need an in-pane position. Leave room for
                // the title, inline update, settings and close controls.
                top = max(top, paneTop + (largeText || bold ? 90 : 84))
                bottom -= 64
                if bus.panel == .widgets || room.rightWidget { right -= 70 }
            }
        }
        let width = min(400, max(0, right - left))
        // Stay near the clock where there is room to keep it readable.
        if pane.showClock && left == inset {
            let digits = CabinClock.digitSize(size, narrow: pane.compact)
            let end = pane.headerTop + ceil((max(36, digits) + CabinClock.dateSize(digits)) * 1.3) + 1 + gap
            if bottom - end >= 132 { top = max(top, end) }
        }
        let x = left
        let height = max(0, bottom - top)
        guard width >= 120, height >= 44 else {
            banners = nil
            toast = nil
            return
        }
        let both = notes && message
        if both && height < 88 && width >= 280 {
            let first = floor((width - gap) * 0.58)
            banners = CGRect(x: x, y: top, width: first, height: height)
            toast = CGRect(x: x + first + gap, y: top, width: width - first - gap, height: height)
            return
        }
        let separation = both ? min(gap, max(0, height - 88)) : 0
        let textHeight: CGFloat
        if !message || (both && height < 88) { textHeight = 0 }
        else if both { textHeight = min(112, max(44, floor((height - separation) * 0.39))) }
        else { textHeight = min(height, 142) }
        let first = notes ? min(390, height - textHeight - separation) : 0
        banners = notes ? CGRect(x: x, y: top, width: width, height: first) : nil
        toast = textHeight > 0 ? CGRect(x: x, y: top + first + separation, width: width, height: textHeight) : nil
    }
}

private struct RoomBannerFrame: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

extension EnvironmentValues {
    var roomBannerFrame: CGRect? {
        get { self[RoomBannerFrame.self] }
        set { self[RoomBannerFrame.self] = newValue }
    }
}

/// A long notice may need to scroll in a shallow window.
struct RoomNoticeSlot<Content: View>: View {
    let bounds: CGRect
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content().fixedSize(horizontal: false, vertical: true)
            ScrollView { content() }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: bounds.width, height: bounds.height, alignment: .top)
        .clipped()
        .position(x: bounds.midX, y: bounds.midY)
    }
}

struct RoomNoticeLayer: View {
    @EnvironmentObject private var room: RoomController
    @EnvironmentObject private var bus: RoomBus
    @Environment(\.dynamicTypeSize) private var text
    @Environment(\.legibilityWeight) private var weight

    @MainActor static func dismiss(_ notice: String, in room: RoomController) {
        guard room.foreground, room.resting == .awake, !room.bus.browserVisible, room.toast == notice,
              !room.bus.phoneCardVisible, room.bus.media.invitation == nil,
              !room.deciding, room.overlay == nil else { return }
        room.userInput()
        room.toast = nil
    }

    var body: some View {
        GeometryReader { box in
            let layout = RoomNoticeLayout(size: box.size, room: room, largeText: text.isAccessibilitySize,
                                          bold: weight == .bold)
            if let phone = bus.phoneOverlay {
                let touched = room.interruptionInput
                phone().environment(\.roomBannerFrame, layout.banners)
                    .simultaneousGesture(TapGesture().onEnded { touched?() })
                    .simultaneousGesture(DragGesture().onEnded { _ in touched?() })
            }
            if let frame = layout.toast, let notice = room.toast {
                RoomNoticeSlot(bounds: frame) {
                    Button {
                        Self.dismiss(notice, in: room)
                    } label: {
                        Text(notice)
                            .font(.headline).multilineTextAlignment(.center)
                            .dynamicTypeSize(...DynamicTypeSize.xLarge)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16).padding(.vertical, 13)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .cabinGlass()
                    }
                    .buttonStyle(.plain).foregroundStyle(.white)
                    .accessibilityIdentifier("room.notice.dismiss")
                }
            }
        }
    }
}

private struct RoomSettingsButton: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    let size: CGFloat

    var body: some View {
        Button { room.present(.settings) } label: {
            Image(systemName: "gearshape.fill")
        }
        .buttonStyle(CabinOrb(size: size))
        .overlay(alignment: .bottomTrailing) { statusDot }
        .accessibilityLabel(cabinText("Settings", "設定", "设置", "設定"))
        .accessibilityValue(statusText)
        .accessibilityIdentifier("room.settings")
        .keyboardShortcut(",", modifiers: .command)
    }

    private var statusDot: some View {
        let ready = bus.link.status == .ready && !room.muted
        return Group {
            if room.muted {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 11, weight: .bold)).padding(5)
                    .background(Circle().fill(CabinPaint.pine))
            } else if bus.link.status == .reconnecting || bus.link.status == .enrolling {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11, weight: .bold)).padding(5)
                    .background(Circle().fill(Color(white: 0.26)))
            } else if bus.link.status == .damaged || bus.link.status == .offline || bus.link.status == .serviceUnavailable {
                Image(systemName: bus.link.status == .offline ? "wifi.slash" : "exclamationmark")
                    .font(.system(size: 11, weight: .bold)).padding(5)
                    .background(Circle().fill(Color(white: 0.23)))
            } else {
                Circle().fill(ready ? Color.mint : Color(white: 0.83))
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(.black.opacity(0.4), lineWidth: 1.7))
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private var statusText: String {
        if room.muted { return cabinText("Microphone locked", "マイクをロック中", "麦克风已锁定", "麥克風已鎖定") }
        return bus.link.status.caption
    }
}

struct RoomPanelActions: View {
    @EnvironmentObject private var room: RoomController
    let showSettings: Bool
    let closeID: String
    var backToWidgets = false
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if showSettings {
                UpdateBadge(releases: room.releases)
                RoomSettingsButton(size: 44)
            }
            Button(action: close) { Image(systemName: backToWidgets ? "chevron.backward" : "xmark") }
                .buttonStyle(CabinOrb(size: 44))
                .accessibilityLabel(backToWidgets
                    ? cabinText("Back to widgets", "ウィジェットに戻る", "返回小组件", "返回小工具")
                    : cabinText("Close", "閉じる", "关闭", "關閉"))
                .accessibilityIdentifier(closeID)
        }
        .fixedSize()
    }
}

/// Buttons and drags belong to the card and page order that were visible
/// together. An old action must not cancel a new spotlight or displace captions.
struct RoomCardPosition: Equatable {
    let panel: RoomPanel
    let selected: String?
    let presentation: UUID?
    let session: UUID
    let visit: UUID
    let cards: [String]
    let inCall: Bool

    @MainActor init(_ room: RoomController) {
        panel = room.bus.panel
        selected = room.bus.selectedWidget
        presentation = room.cardPresentation
        session = room.accessSession
        visit = room.cardVisit
        cards = room.nextCards
        inCall = room.inConversation
    }

    @MainActor func current(in room: RoomController) -> Bool {
        room.foreground && room.resting == .awake && room.overlay == nil && !room.bus.browserVisible &&
            !room.rightOccupied && !room.deciding && self == RoomCardPosition(room)
    }

    @MainActor func turn(_ movement: RoomMovement, in room: RoomController) {
        guard current(in: room), panel == .widgets || room.rightWidget,
              movement == .next || movement == .previous else { return }
        room.changeCard(movement)
    }

    @MainActor func open(_ item: String, in room: RoomController) {
        guard current(in: room) else { return }
        room.open(item)
    }

    /// The right position can be occupied by a scheduled card even when
    /// the window has no room for the three position buttons.
    @MainActor func conversationAction(in room: RoomController) -> (@MainActor () -> Void)? {
        guard current(in: room), room.rightWidget, !inCall,
              let owner = room.bus.link.verifiedMediaOwner else { return nil }
        return { [weak room] in
            guard let room, current(in: room), room.rightWidget,
                  room.bus.link.verifiedMediaOwner == owner else { return }
            room.move(to: .chat, preferScheduled: false)
        }
    }
}

/// The view never stores a fractional card offset between presentations.
struct RoomPageDrag: Equatable {
    let size: CGSize
    let position: RoomCardPosition
    let scrolling: Bool

    @MainActor init(room: RoomController, size: CGSize, scrolling: Bool) {
        self.size = size
        position = RoomCardPosition(room)
        self.scrolling = scrolling
    }

    @MainActor func finish(room: RoomController, size: CGSize, movement: RoomMovement) {
        guard size == self.size, position.current(in: room) else { return }
        room.userInput()
        room.swipe(movement, scrollingContent: scrolling)
    }
}

struct RoomSurface: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var scrollRegion = CGRect.null
    @State private var drag: RoomPageDrag?
    private var narrowText: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        GeometryReader { bounds in
            let size = bounds.size
            let layout = RoomPaneLayout(size: size, room: room, largeText: narrowText)
            let compact = layout.compact
            let short = layout.short
            ZStack {
                if room.resting == .manual && bus.phoneCardVisible {
                    Color.black.opacity(0.72).ignoresSafeArea()
                } else {
                    roomTargets(size: size, compact: compact)
                }
                if layout.settings == .header {
                    header(size: size, layout: layout)
                        .transition(.identity)
                }
                if bus.panel != .center || room.rightOccupied {
                    pane(layout: layout)
                        .transition(.opacity)
                }
                if layout.settings == .header {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if bus.panel == .center {
                            invitation
                        }
                        if !short || bus.panel == .center {
                            floorControls
                        }
                    }
                    .padding(.bottom, short ? 2 : 9)
                }
                liveExtras(size: size, layout: layout)
            }
            .frame(width: size.width, height: size.height)
            // The dimming layer is translucent so the sleeping artwork can
            // remain visible. Hide the entire foreground without replacing
            // its views, which keeps the selected card and editor state.
            .opacity(room.restingCoverVisible ? 0 : 1)
            .animation(nil, value: room.restingCoverVisible)
            .background(CabinArt())
            .animation(reduced ? nil : .easeInOut(duration: 0.25), value: bus.panel)
            .simultaneousGesture(DragGesture(minimumDistance: 16)
                .onChanged { value in
                    if drag == nil {
                        drag = RoomPageDrag(room: room, size: size, scrolling: scrollRegion.contains(value.startLocation))
                    }
                }
                .onEnded { value in
                    let direction = RoomMovement(dx: value.translation.width, dy: value.translation.height,
                                                 viewWidth: size.width)
                    drag?.finish(room: room, size: size, movement: direction)
                    drag = nil
                })
            .onChange(of: room.foreground) { _, _ in drag = nil }
            .onChange(of: room.restingCoverVisible) { _, _ in drag = nil }
            .onChange(of: bus.browserVisible) { _, _ in drag = nil }
            .onDisappear { drag = nil }
            .coordinateSpace(name: CardScrollRegion.space)
            .onPreferenceChange(CardScrollRegion.self) { scrollRegion = $0 }
            .simultaneousGesture(TapGesture().onEnded { room.userInput() })
            .foregroundStyle(.white)
            .tint(CabinPaint.honey)
            .allowsHitTesting(!room.restingCoverVisible)
        }
    }

    @ViewBuilder private func liveExtras(size: CGSize, layout: RoomPaneLayout) -> some View {
        let inset = layout.inset
        let short = layout.short
        if let strips = layout.strips {
            RoomLiveStrips(layout: strips)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.trailing, inset)
                .padding(.top, strips.top)
        }
        if let conversation = room.deferredConversation {
            DeferredConversationBar(conversation: conversation)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.horizontal, inset)
                .padding(.bottom, short ? 6 : 16)
        }
        if let top = layout.attentionTop {
            RoomAttentionStrip()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.horizontal, inset)
                .padding(.top, top)
        }
        if let frame = layout.secondaryFrame, let item = room.secondary {
            let close = room.closeAction(for: item)
            let presentation = room.cardPresentation
            Group {
                if frame.height <= 175 {
                    HStack(spacing: 8) {
                        if !room.compactSecondary {
                            Button {
                                guard room.secondary == item, room.cardPresentation == presentation,
                                      room.foreground, room.rightOccupied, !bus.phoneCardVisible,
                                      !room.deciding, room.overlay == nil else { return }
                                room.compactSecondary = true
                            } label: {
                                Label(cabinText("Show widget", "ウィジェットを表示", "显示小组件", "顯示小工具"), systemImage: "rectangle.stack")
                                    .lineLimit(1).frame(minHeight: 44)
                            }.buttonStyle(.plain)
                        } else if item == NativeCard.player, let player = bus.player {
                            player()
                        } else if let panel = bus.widget {
                            panel(item)
                        }
                        Button(action: close) { Image(systemName: "xmark") }
                            .buttonStyle(CabinOrb(size: 44))
                            .accessibilityLabel(cabinText("Close widget", "ウィジェットを閉じる", "关闭小组件", "關閉小工具"))
                            .accessibilityIdentifier("widgets.close")
                    }
                    .padding(.horizontal, 10)
                } else {
                    WidgetPane(item: item)
                }
            }
            .frame(width: frame.width, height: frame.height)
            .cabinGlass()
            .environment(\.colorScheme, .dark)
            .position(x: frame.midX, y: frame.midY)
        }
    }

    @ViewBuilder private func roomTargets(size: CGSize, compact: Bool) -> some View {
        let centerWidth = min(size.width * 0.6, max(size.width * 0.33, size.height * 0.48))
        if bus.panel == .center && !room.rightOccupied {
            HStack(spacing: 0) {
                sideTarget(panel: .widgets, width: (size.width - centerWidth) * 0.5)
                Button(action: room.tapMuse) {
                    Color.clear.frame(width: centerWidth, height: size.height * 0.64).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(room.local ? cabinText("Pair with Muse", "Museとペアリング", "与 Muse 配对", "與 Muse 配對") :
                                     cabinText("Talk to Muse", "Museと話す", "与 Muse 交谈", "與 Muse 交談"))
                .accessibilityValue(CabinAvatarBadge.visible(in: bus)?.caption() ?? "")
                .accessibilityIdentifier("room.avatar")
                sideTarget(panel: .chat, width: (size.width - centerWidth) * 0.5)
            }
        } else {
            Button {
                if room.rightOccupied { room.tapMuse() }
                else { room.move(to: .center) }
            } label: {
                Color.clear.contentShape(Rectangle())
            }.buttonStyle(.plain)
            .accessibilityLabel(room.rightOccupied ? cabinText("Interrupt response", "応答を中断", "打断回答", "打斷回答") :
                                 cabinText("Return to the room", "部屋に戻る", "返回房间", "返回房間"))
            .accessibilityIdentifier("room.return")
            // The visible Close button already returns from an ordinary pane.
            // Keep the separate interrupt action available during a call.
            .accessibilityHidden(!room.rightOccupied)
        }
    }

    private func sideTarget(panel: RoomPanel, width: CGFloat) -> some View {
        let left = panel == .widgets
        return Button { room.move(to: panel) } label: {
            ZStack(alignment: left ? .leading : .trailing) {
                Color.clear
                Image(systemName: left ? "chevron.left" : "chevron.right")
                    .font(.system(size: 23, weight: .medium, design: .rounded))
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(.black.opacity(0.18)))
                    .shadow(color: .black.opacity(0.5), radius: 5, y: 2)
                    .padding(.horizontal, min(25, width * 0.1))
            }
            .frame(width: width).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(left ? cabinText("Open widgets", "ウィジェットを開く", "打开小组件", "開啟小工具")
                                 : cabinText("Open conversation", "会話を開く", "打开对话", "開啟對話"))
        .accessibilityIdentifier(left ? "room.widgets" : "room.chat")
        .keyboardShortcut(left ? .leftArrow : .rightArrow, modifiers: [.command])
    }

    private func header(size: CGSize, layout: RoomPaneLayout) -> some View {
        VStack {
            HStack(alignment: .top) {
                if layout.showClock {
                    CabinClock(date: room.now, size: size, narrow: layout.compact).equatable()
                }
                Spacer(minLength: 0)
                UpdateBadge(releases: room.releases)
                RoomSettingsButton(size: layout.settingsSize)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, layout.inset)
        .padding(.top, layout.headerTop)
    }

    @ViewBuilder private var invitation: some View {
        if room.local {
            RoomWelcomeActions()
        } else if !bus.media.inCall {
            HStack(spacing: 12) {
                Button(action: room.tapMuse) {
                    Label(room.muted ? cabinText("Mic locked", "ロック中", "麦克风已锁定", "麥克風已鎖定") : cabinText("Talk", "話しかける", "交谈", "交談"),
                          systemImage: room.muted ? "mic.slash.fill" : "waveform")
                }.buttonStyle(CabinPill())
                Image(systemName: "moon.fill")
                    .font(.title3)
                    .frame(width: 50, height: 50)
                    .background(Circle().fill(.black.opacity(0.35)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.3)))
                    .contentShape(Circle())
                    .accessibilityAddTraits(.isButton)
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.8).exclusively(before: TapGesture()).onEnded {
                        switch $0 {
                        case .first: room.toggleMute()
                        case .second: room.sleep(manual: true)
                        }
                    })
                    .accessibilityLabel(cabinText("Rest", "休止", "休息", "休息"))
                    .accessibilityHint(cabinText("Tap to rest. Hold to toggle the microphone lock.",
                                                 "タップで休止します。長押しでマイクロックを切り替えます。", "轻点进入休息模式。长按可锁定或解锁麦克风。", "點一下進入休息模式。長按可鎖定或解鎖麥克風。"))
                    .accessibilityIdentifier("room.rest")
                    .accessibilityAction { room.sleep(manual: true) }
                    .accessibilityAction(named: Text(cabinText("Toggle microphone lock", "マイクロックの切り替え",
                            "锁定或解锁麦克风", "鎖定或解鎖麥克風"))) { room.toggleMute() }
            }
        }
    }

    private var floorControls: some View {
        HStack(spacing: 0) {
            ForEach(RoomPanel.allCases) { panel in
                let selected = bus.panel == panel
                let openSample = panel == .chat && room.tour == .widgets
                let action: @MainActor () -> Void = openSample ? room.sampleButtonAction : { room.move(to: panel) }
                Button(action: action) {
                    Capsule()
                        .fill(selected ? .white : .white.opacity(0.58))
                        .frame(width: selected ? 22 : 8, height: 8)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(panel.positionLabel(sample: room.tour != .off))
                .accessibilityIdentifier("position.\(panel.rawValue)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func pane(layout: RoomPaneLayout) -> some View {
        let chat = bus.panel == .chat || room.rightOccupied
        let rightWidget = room.rightWidget
        let compact = layout.compact && !layout.sideBySide
        let inline = layout.settings == .panel
        return HStack(alignment: .bottom) {
            if chat && !compact { Spacer(minLength: 0) }
            Group {
                if bus.phoneCardVisible, let phone = bus.phoneCard {
                    phone()
                } else if chat && !rightWidget {
                    TalkPane(showSettings: inline)
                } else {
                    WidgetPane(showSettings: inline)
                }
            }
            .frame(width: layout.paneSize.width, height: layout.paneSize.height)
            .cabinGlass()
            .environment(\.colorScheme, .dark)
            if !chat && !compact { Spacer(minLength: 0) }
        }
        .padding(.horizontal, layout.inset)
        .padding(.bottom, layout.bottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}

private struct UpdateBadge: View {
    @ObservedObject var releases: RoomReleases
    @EnvironmentObject var room: RoomController
    @EnvironmentObject private var bus: RoomBus
    var body: some View {
        if !bus.phoneCardVisible, RoomStandbyAction.visible(in: room, releases: releases) == .updates {
            Button(action: RoomStandbyAction.updates.tap(in: room, releases: releases)) {
                Image(systemName: "arrow.down.circle")
            }.buttonStyle(CabinOrb(size: 44))
            .accessibilityLabel(cabinText("New MusePad version", "MusePadの新しいバージョン", "MusePad 有新版本", "MusePad 有新版本"))
            .accessibilityIdentifier("room.update")
        }
    }
}

extension RoomPanel {
    func positionLabel(sample: Bool, in language: CabinLanguage = .current) -> String {
        switch self {
        case .widgets: return language.select("Left panel, widgets", "左の画面、ウィジェット", "左侧页面，小组件", "左側頁面，小工具")
        case .center: return language.select("Center panel, room", "中央の画面、部屋", "中间页面，房间", "中間頁面，房間")
        case .chat where sample:
            return language.select("Right panel, sample chat", "右の画面、サンプル会話", "右侧页面，示例对话", "右側頁面，範例對話")
        case .chat: return language.select("Right panel, conversation", "右の画面、会話", "右侧页面，对话", "右側頁面，對話")
        }
    }

    var caption: String {
        switch self {
        case .widgets: return cabinText("Widgets", "ウィジェット", "小组件", "小工具")
        case .center: return cabinText("Room", "部屋", "房间", "房間")
        case .chat: return cabinText("Conversation", "会話", "对话", "對話")
        }
    }
}

extension LinkStatus {
    var caption: String {
        switch self {
        case .unpaired: return cabinText("On this iPad", "このiPadのみ", "这台 iPad 上", "這部 iPad 上")
        case .enrolling: return cabinText("Pairing", "ペアリング中", "配对中", "配對中")
        case .reconnecting: return cabinText("Reconnecting", "再接続中", "正在重新连接", "正在重新連線")
        case .offline: return cabinText("No network", "ネットワークに未接続", "无网络", "無網路")
        case .serviceUnavailable: return cabinText("Muse unavailable", "Museに接続できません", "无法连接 Muse", "無法連線至 Muse")
        case .unavailable: return cabinText("Check registration", "登録情報を確認してください", "检查注册信息", "檢查註冊資訊")
        case .ready: return cabinText("Connected", "接続済み", "已连接", "已連線")
        case .damaged: return cabinText("Pair again", "再ペアリングが必要です", "重新配对", "重新配對")
        }
    }
}
#endif
