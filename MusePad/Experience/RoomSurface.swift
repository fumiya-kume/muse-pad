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
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .lineLimit(2)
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
                if bus.media.video, let stream = bus.videoSurface {
                    CabinPaint.pine
                    stream()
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
                if bus.link.vaultAccess == .ready, let url = bus.link.avatar, let avatar = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: avatar).resizable().scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable().scaledToFit().foregroundStyle(CabinPaint.cream)
                }
            }
            .frame(width: edge, height: edge)
            .overlay {
                if bus.link.vaultAccess == .ready, let clip = bus.link.avatarVideo {
                    ContentAvatarClip(url: clip, active: room.foreground && !bus.browserVisible && !reduced)
                        .id(bus.link.owner)
                }
            }.clipShape(Circle())
            .overlay(Circle().stroke(.white.opacity(0.3), lineWidth: 1.5))
            if bus.panel == .center {
                Text(cabinText("Ask Muse to design your room", "Museに部屋のデザインを頼んでみましょう"))
                    .font(.headline).multilineTextAlignment(.center).foregroundStyle(.white)
            }
        }
        .offset(x: pan.offsetX, y: pan.offsetY * 2.5)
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
                    .accessibilityLabel(cabinText("Seconds until the call ends", "会話終了までの秒数"))
                    .accessibilityValue(String(remaining))
                    .accessibilityIdentifier("wake.countdown")
            }
            Button(action: conversation.end) {
                Image(systemName: "phone.down.fill").font(.system(size: 22, weight: .semibold))
            }
            .buttonStyle(CabinPill(warning: true))
            .fixedSize()
            .layoutPriority(2)
            .accessibilityLabel(cabinText("End conversation", "会話を終了"))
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
                Label(cabinText("Pair Muse", "Museと接続"), systemImage: "iphone.gen3.radiowaves.left.and.right")
            }
            .buttonStyle(CabinPill())
            .accessibilityIdentifier("room.pair")
            Button { begin?() } label: {
                Text(afterCall ? cabinText("Tour after the call", "通話後に体験できます")
                               : cabinText("Take a tour", "試してみる"))
            }
            .buttonStyle(CabinPill(primary: false))
            .disabled(begin == nil)
            .accessibilityIdentifier("room.tour")
        }
        .padding(.horizontal, 12)
    }
}

/// Keep live controls in a bounded part of the header. A narrow window has
/// room below the clock, while a wider one can use the clock's trailing side.
struct RoomLiveStripLayout {
    let timer: Bool
    let title: String?
    let top: CGFloat
    let width: CGFloat
    let stacked: Bool
    let rowHeight: CGFloat
    var height: CGFloat { stacked ? rowHeight * 2 + 8 : rowHeight }
    var timerWidth: CGFloat { title != nil && !stacked ? (width - 8) * 0.54 : width }

    @MainActor init?(room: RoomController, size: CGSize, compact: Bool, inset: CGFloat,
                     headerTop: CGFloat, settingsSize: CGFloat, bottom: CGFloat, largeText: Bool) {
        let bus = room.bus
        let timer = room.timer.started && !(bus.panel == .widgets && room.chosen == NativeCard.timer)
        let music = bus.media.playing && bus.player != nil &&
            !(bus.panel == .widgets && room.chosen == NativeCard.player)
        let title = music ? bus.media.playerTitle : nil
        guard timer || title != nil else { return nil }

        let available = max(0, size.width - inset * 2)
        let besideClock = available - size.width * (compact ? 0.62 : 0.36) - 8
        let belowClock = besideClock < 138
        let digits = CabinClock.digitSize(size, narrow: compact)
        let clockHeight = ceil((max(36, digits) + CabinClock.dateSize(digits)) * 1.3) + 1
        let top = headerTop + (belowClock ? max(clockHeight, settingsSize) : settingsSize) + 8
        let width = belowClock ? available : besideClock
        let both = timer && title != nil
        let stacked = both && !belowClock && width < 400
        let roomForRows = size.height - bottom - 300 - 8 - top
        let limit = stacked ? (roomForRows - 8) / 2 : roomForRows
        self.timer = timer
        self.title = title
        self.top = top
        self.width = min(width, both && !stacked ? 530 : 290)
        self.stacked = stacked
        rowHeight = largeText ? min(70, max(44, floor(limit))) : 44
    }
}

struct RoomLiveStrips: View {
    @EnvironmentObject var bus: RoomBus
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
                Button { bus.openPlayer?() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "music.note").font(.system(size: 18, weight: .semibold))
                        Text(title).lineLimit(1).minimumScaleFactor(0.6)
                    }
                    .padding(.horizontal, 12)
                    .frame(minWidth: 44, minHeight: 44, maxHeight: layout.rowHeight)
                    .cabinGlass(radius: 23)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(cabinText("Open player", "プレーヤーを開く") + " " + title)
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
        let tall = room.bus.panel == .chat || room.rightOccupied || room.shownWidget?.full == true || largeText
        let reserved: CGFloat = deferred ? 84 : (room.rightOccupied || short ? 0 : 53)
        let margin = short ? 10 : max(18, size.height * 0.033)
        let ratio: CGFloat = compact ? (tall ? 0.55 : 0.48) : (tall ? 0.78 : 0.56)
        let strips = settings == .header ? RoomLiveStripLayout(
            room: room, size: size, compact: compact, inset: inset, headerTop: headerTop,
            settingsSize: settingsSize, bottom: reserved + margin, largeText: largeText
        ) : nil
        let stripBottom = strips.map { $0.top + $0.height } ?? 0
        let headerBottom = max(headerTop + settingsSize, stripBottom)
        let clearance: CGFloat = room.rightOccupied ? 28 : max(90, headerBottom + 8 + margin)
        let usable = size.height - reserved - (short ? 20 : clearance)
        let desired = max(310, min(size.height * ratio, tall ? 760 : 475))
        self.compact = compact
        self.short = short
        self.inset = inset
        self.settings = settings
        self.settingsSize = settingsSize
        self.headerTop = headerTop
        self.strips = strips
        bottom = reserved + margin
        paneSize = CGSize(width: max(0, compact ? size.width - inset * 2 : min(538, size.width * 0.447)),
                          height: max(100, min(usable, desired)))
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
        .accessibilityLabel(cabinText("Settings", "設定"))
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
        if room.muted { return cabinText("Microphone locked", "マイクをロック中") }
        return bus.link.status.caption
    }
}

struct RoomPanelActions: View {
    let showSettings: Bool
    let closeID: String
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if showSettings { RoomSettingsButton(size: 44) }
            Button(action: close) { Image(systemName: "xmark") }
                .buttonStyle(CabinOrb(size: 44))
                .accessibilityLabel(cabinText("Close", "閉じる"))
                .accessibilityIdentifier(closeID)
        }
        .fixedSize()
    }
}

struct RoomSurface: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var scrollRegion = CGRect.null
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
            .background(CabinArt())
            .animation(reduced ? nil : .easeInOut(duration: 0.25), value: bus.panel)
            .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { value in
                guard room.resting == .awake, room.overlay == nil else { return }
                room.touch()
                room.swipe(RoomMovement(dx: value.translation.width, dy: value.translation.height, viewWidth: size.width),
                           scrollingContent: scrollRegion.contains(value.startLocation))
            })
            .coordinateSpace(name: CardScrollRegion.space)
            .onPreferenceChange(CardScrollRegion.self) { scrollRegion = $0 }
            .simultaneousGesture(TapGesture().onEnded { room.touch() })
            .foregroundStyle(.white)
            .tint(CabinPaint.honey)
        }
    }

    @ViewBuilder private func liveExtras(size: CGSize, layout: RoomPaneLayout) -> some View {
        let compact = layout.compact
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
        if room.rightOccupied, !bus.phoneCardVisible, let item = room.secondary {
            if compact {
                VStack(spacing: 6) {
                    if room.compactSecondary {
                        WidgetPane(item: item)
                            .frame(height: max(150, size.height * 0.34))
                            .cabinGlass()
                            .environment(\.colorScheme, .dark)
                    } else {
                        Button { room.compactSecondary = true } label: {
                            Label(cabinText("Show widget", "ウィジェットを表示"), systemImage: "rectangle.stack")
                        }.buttonStyle(CabinPill())
                    }
                    Spacer(minLength: 0)
                }.padding(inset)
            } else {
                let width = min(538, size.width * 0.447)
                WidgetPane(item: item)
                    .frame(width: width, height: min(475, size.height * 0.56))
                    .cabinGlass()
                    .environment(\.colorScheme, .dark)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.horizontal, inset)
                    .padding(.bottom, short ? 10 : max(18, size.height * 0.033))
            }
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
                .accessibilityLabel(room.local ? cabinText("Pair with Muse", "Museとペアリング") :
                                     cabinText("Talk to Muse", "Museと話す"))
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
            .accessibilityLabel(room.rightOccupied ? cabinText("Interrupt response", "応答を中断") :
                                 cabinText("Return to the room", "部屋に戻る"))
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
        .accessibilityLabel(left ? cabinText("Widgets", "ウィジェット") : cabinText("Conversation", "会話"))
        .accessibilityIdentifier(left ? "room.widgets" : "room.chat")
        .keyboardShortcut(left ? .leftArrow : .rightArrow, modifiers: [.command])
    }

    private func header(size: CGSize, layout: RoomPaneLayout) -> some View {
        VStack {
            HStack(alignment: .top) {
                if !(room.shownWidget?.full == true && bus.panel == .widgets) {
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
                    Label(room.muted ? cabinText("Mic locked", "ロック中") : cabinText("Talk", "話しかける"),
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
                    .accessibilityLabel(cabinText("Rest", "休止"))
                    .accessibilityHint(cabinText("Tap to rest. Hold to toggle the microphone lock.",
                                                 "タップで休止します。長押しでマイクロックを切り替えます。"))
                    .accessibilityIdentifier("room.rest")
                    .accessibilityAction { room.sleep(manual: true) }
                    .accessibilityAction(named: Text(cabinText("Toggle microphone lock", "マイクロックの切り替え"))) { room.toggleMute() }
            }
        }
    }

    private var floorControls: some View {
        HStack(spacing: 0) {
            ForEach(RoomPanel.allCases) { panel in
                let selected = bus.panel == panel
                Button { room.move(to: panel) } label: {
                    Capsule()
                        .fill(selected ? .white : .white.opacity(0.58))
                        .frame(width: selected ? 22 : 8, height: 8)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(panel.caption)
                .accessibilityIdentifier("position.\(panel.rawValue)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func pane(layout: RoomPaneLayout) -> some View {
        let chat = bus.panel == .chat || room.rightOccupied
        let rightWidget = room.rightWidget
        let compact = layout.compact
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
    var body: some View {
        if releases.state == .newer {
            Button { room.present(.updates) } label: {
                Image(systemName: "arrow.down.circle")
            }.buttonStyle(CabinOrb(size: 46))
            .accessibilityLabel(cabinText("New MusePad version", "MusePadの新しいバージョン"))
        }
    }
}

extension RoomPanel {
    var caption: String {
        switch self {
        case .widgets: return cabinText("Widgets", "ウィジェット")
        case .center: return cabinText("Room", "部屋")
        case .chat: return cabinText("Conversation", "会話")
        }
    }
}

extension LinkStatus {
    var caption: String {
        switch self {
        case .unpaired: return cabinText("On this iPad", "このiPadのみ")
        case .enrolling: return cabinText("Pairing", "ペアリング中")
        case .reconnecting: return cabinText("Reconnecting", "再接続中")
        case .offline: return cabinText("No network", "ネットワークに未接続")
        case .serviceUnavailable: return cabinText("Muse unavailable", "Museに接続できません")
        case .unavailable: return cabinText("Check registration", "登録情報を確認してください")
        case .ready: return cabinText("Connected", "接続済み")
        case .damaged: return cabinText("Pair again", "再ペアリングが必要です")
        }
    }
}
#endif
