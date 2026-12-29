#if os(iOS)
import SwiftUI
import UIKit

@main
struct MusePadApp: App {
    @StateObject private var room = RoomController()

    var body: some Scene {
        WindowGroup {
            CabinWindow()
                .environmentObject(room)
                .environmentObject(room.bus)
        }
    }
}

private struct CabinSnapshot: Equatable {
    var phase: RoomPhase
    var deferring, recording, unlocked, playing, trusted, phonePrompt, training: Bool
    var spokenPrompt: UUID?
    var call, invitation, browser, phone, busy, allowed, protected, muted, linked, night: Bool
    var owner: String?
    var status: LinkStatus
    var rest: CabinRest
    var overlay: RoomOverlay?
}

private struct CabinWindow: View {
    @EnvironmentObject var room: RoomController
    @EnvironmentObject var bus: RoomBus
    @Environment(\.scenePhase) private var phase
    private var state: CabinSnapshot {
        CabinSnapshot(phase: bus.media.phase, deferring: bus.media.deferringCard, recording: bus.media.noteRecording,
                      unlocked: room.unlocked, playing: bus.media.playing, trusted: bus.trustedDevicePresent,
                      phonePrompt: bus.phonePromptVisible, training: bus.trainingVisible,
                      spokenPrompt: bus.spokenPromptID, call: bus.media.inCall,
                      invitation: bus.media.invitation != nil, browser: bus.browserVisible,
                      phone: bus.phoneCardVisible, busy: bus.phoneBusy, allowed: bus.presenceAllowed,
                      protected: bus.passcodeSet, muted: room.muted, linked: !room.local,
                      night: room.isNight, owner: bus.link.owner, status: bus.link.status,
                      rest: room.resting, overlay: room.overlay)
    }

    var body: some View {
        ZStack {
            RoomSurface()
                .disabled(room.restingCoverVisible || bus.browserVisible || room.deciding)
                .accessibilityHidden(room.restingCoverVisible || bus.browserVisible || room.deciding)
            if room.restingCoverVisible { sleeping }
            if bus.browserVisible, let browser = bus.browser { browser() }
            if let training = bus.trainingOverlay, !bus.browserVisible, !bus.phoneBusy,
               !bus.phonePromptVisible, bus.spokenPromptID == nil, !bus.phoneCardVisible {
                training()
            }
            if let overlay = bus.contentOverlay { overlay() }
            if let phone = bus.phoneOverlay { phone() }
            if bus.media.inCall, room.overlay == nil, bus.phonePromptVisible || bus.spokenPromptID != nil || bus.trainingVisible {
                VStack {
                    HStack {
                        Spacer()
                        Button(action: bus.endCall) { Image(systemName: "phone.down.fill") }
                            .buttonStyle(CabinPill(warning: true))
                            .accessibilityLabel(cabinText("End conversation", "会話を終了"))
                            .accessibilityIdentifier("decision.end")
                    }
                    Spacer()
                }.padding(12)
            }
            if let notice = room.toast, room.resting == .awake, !room.deciding, !bus.browserVisible {
                VStack {
                    Button { room.toast = nil } label: {
                        Text(notice)
                            .font(.headline).multilineTextAlignment(.center)
                            .padding(.horizontal, 22).padding(.vertical, 13)
                            .cabinGlass(radius: 24)
                    }.buttonStyle(.plain).foregroundStyle(.white)
                    Spacer()
                }.padding(24)
            }
            if phase != .active || !room.foreground { PrivacyShade() }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if phase == .active, room.showRestore, room.brightnessRecovery == .room {
                BrightnessRecoveryButton()
            }
        }
        .tint(CabinPaint.pine)
        .sheet(item: $room.overlay, onDismiss: room.closeOverlay) { route in
            RoomSheet(route: route)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if phase == .active, room.showRestore, room.brightnessRecovery == .approval {
                        BrightnessRecoveryButton()
                    }
                }
                .overlay { if phase != .active || !room.foreground { PrivacyShade() } }
                .presentationBackground(.regularMaterial)
                .presentationCornerRadius(30)
                .tint(CabinPaint.action)
        }
        .onChange(of: phase, initial: true) { _, current in room.phaseChanged(current) }
        .onChange(of: state) { previous, current in
            room.sync()
            if (previous.call || previous.invitation || previous.phone) &&
                !current.call && !current.invitation && !current.phone {
                room.finishedActivity(deferred: previous.deferring)
            }
            if previous.overlay != nil && current.overlay == nil { room.touch() }
            if previous.browser && !current.browser { room.touch() }
            if previous.recording && !current.recording { room.touch() }
            if previous.phonePrompt && !current.phonePrompt { room.touch() }
            if previous.training && !current.training { room.touch() }
            if previous.spokenPrompt != nil && current.spokenPrompt == nil { room.touch() }
        }
        .onChange(of: bus.widgets) { _, _ in room.reconcileDeck() }
        .onChange(of: bus.player != nil) { _, _ in room.reconcileDeck() }
        .onChange(of: bus.scheduledWidget) { _, _ in room.scheduleChanged() }
        .onChange(of: bus.memo) { _, _ in room.scheduleChanged() }
        .onChange(of: bus.link.sending) { _, sending in
            if !sending { room.restoreDisplay(); room.touch() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.brightnessDidChangeNotification)) { _ in
            room.reconcileBrightness()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            room.protectionLost()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            if phase == .active { room.phaseChanged(phase) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            room.now = Date()
            room.restoreDisplay()
            room.handleIdle()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            room.now = Date()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name.NSCalendarDayChanged)) { _ in
            room.now = Date()
        }
        .task(id: room.foreground) {
            guard room.foreground else { return }
            while !Task.isCancelled {
                let time = Date.now
                room.now = time
                let nextMinute = 60 - time.timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
                do { try await Task.sleep(for: .seconds(nextMinute)) } catch { return }
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }

    private var sleeping: some View {
        Button(action: room.wake) {
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.9).ignoresSafeArea()
                Label(cabinText("Tap to wake", "タップして起こす"), systemImage: "sunrise")
                    .foregroundStyle(.white.opacity(0.8)).padding(32)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("rest.wake")
    }
}

private struct PrivacyShade: View {
    var body: some View {
        ZStack {
            CabinPaint.pine.ignoresSafeArea()
            Image(systemName: "star.fill")
                .font(.system(size: 38)).foregroundStyle(CabinPaint.honey)
        }.accessibilityHidden(true)
    }
}
#endif
