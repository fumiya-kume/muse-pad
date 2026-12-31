#if os(iOS)
import SwiftUI
import UIKit

@main
@MainActor struct MusePadApp: App {
    @StateObject private var room: RoomController

    // Install the notification delegate during launch, before a cold-start
    // response can arrive. Exactly one controller serves every scene.
    init() {
        let controller = RoomController(notificationCenter: SystemRoomReminderCenter(), shortcuts: .shared)
        _room = StateObject(wrappedValue: controller)
    }

    var body: some Scene {
        WindowGroup {
            CabinScene()
                .environmentObject(room)
                .environmentObject(room.bus)
        }
    }
}

/// The second root never presents a sheet, attaches service observers or
/// changes the primary window's foreground state.
private struct CabinScene: View {
    @EnvironmentObject var room: RoomController
    @Environment(\.scenePhase) private var phase
    @State private var id = UUID()

    var body: some View {
        ZStack {
            if room.displayWindow == id {
                CabinWindow()
            } else if room.displayWindow != nil {
                ContentUnavailableView(cabinText("MusePad is open in another window", "別のウインドウで使用中です",
                        "MusePad 已在另一个窗口打开", "MusePad 已在另一個視窗開啟"),
                                       systemImage: "rectangle.on.rectangle",
                                       description: Text(cabinText("Return to the first window or close it to use this one.",
                                                                   "元のウインドウに戻るか、閉じてこちらを使用してください。",
                                                                   "请返回第一个窗口，或将其关闭后再使用此窗口。", "請返回第一個視窗，或將其關閉後再使用此視窗。")))
            } else {
                PrivacyShade()
            }
        }
        .onAppear { room.attachWindow(id) }
        .onChange(of: room.displayWindow) { _, window in
            if window == nil && phase == .active { room.attachWindow(id) }
        }
        .onChange(of: phase) { _, next in
            if next == .active && room.displayWindow == nil { room.attachWindow(id) }
        }
        .onDisappear { room.detachWindow(id) }
    }
}

private struct CabinSnapshot: Equatable {
    var phase: RoomPhase
    var deferring, recording, unlocked, playing, trusted, phonePrompt, training: Bool
    var browserDecision, browserPlaying: Bool
    var spokenPrompt: UUID?
    var phoneNotes: [UUID]
    var call, invitation, browser, phone, busy, allowed, protected, muted, linked, night: Bool
    var owner: String?
    var unavailableSince: Date?
    var suspended: Bool
    var awaitingEnd: Bool
    var status: LinkStatus
    var vault: LinkVaultAccess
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
                      browserDecision: bus.browserDecisionVisible, browserPlaying: bus.browserPlaying,
                      spokenPrompt: bus.spokenPromptID, phoneNotes: bus.phoneNoticeIDs,
                      call: bus.media.inCall,
                      invitation: bus.media.invitation != nil, browser: bus.browserVisible,
                      phone: bus.phoneCardVisible, busy: bus.phoneBusy, allowed: bus.presenceAllowed,
                      protected: bus.passcodeSet, muted: room.muted, linked: !room.local,
                      night: room.isNight, owner: bus.link.owner, unavailableSince: bus.link.unavailableSince,
                      suspended: bus.link.suspended, awaitingEnd: bus.link.awaitingCallEnd,
                      status: bus.link.status, vault: bus.link.vaultAccess,
                      rest: room.resting, overlay: room.overlay)
    }

    private var roomContents: some View {
        ZStack {
            RoomSurface()
                .disabled(room.restingCoverVisible || bus.browserVisible || room.deciding)
                .accessibilityHidden(room.restingCoverVisible || bus.browserVisible || room.deciding)
            if room.restingCoverVisible { sleeping }
            if bus.browserVisible, let browser = bus.browser { browser() }
            if let training = bus.trainingOverlay, !bus.browserVisible, !bus.phoneBusy,
               !bus.phonePromptVisible, bus.spokenPromptID == nil, !bus.phoneCardVisible {
                let touched = room.interruptionInput
                training()
                    .simultaneousGesture(TapGesture().onEnded { touched?() })
                    .simultaneousGesture(DragGesture().onEnded { _ in touched?() })
            }
            if let overlay = bus.contentOverlay {
                let visible = bus.spokenPromptID
                overlay()
                    .simultaneousGesture(TapGesture().onEnded {
                        if let visible { room.reviewInput(on: .widget(visible)) }
                    })
                    .simultaneousGesture(DragGesture().onEnded { _ in
                        if let visible { room.reviewInput(on: .widget(visible)) }
                    })
            }
            RoomNoticeLayer()
            if bus.media.inCall, room.overlay == nil, bus.phonePromptVisible || bus.spokenPromptID != nil || bus.trainingVisible {
                VStack {
                    HStack {
                        Spacer()
                        Button(action: bus.endCall) { Image(systemName: "phone.down.fill") }
                            .buttonStyle(CabinPill(warning: true))
                            .accessibilityLabel(cabinText("End conversation", "会話を終了", "结束对话", "結束對話"))
                            .accessibilityIdentifier("decision.end")
                    }
                    Spacer()
                }.padding(12)
            }
        }
    }

    private var shielded: Bool { phase != .active || !room.foreground }

    var body: some View {
        ZStack {
            if room.registrationAvailable {
                roomContents
            } else {
                ContentUnavailableView {
                    Label(cabinText("Room locked", "部屋をロック中", "房间已锁定", "房間已鎖定"), systemImage: "lock.shield")
                } description: {
                    Text(cabinText("Open Settings to check the saved registration. Your room stays private until it can be verified.",
                                   "設定で登録情報を確認してください。確認できるまで部屋の内容は表示されません。",
                                   "请打开设置检查保存的注册信息。验证完成之前，房间内容将保持私密。", "請開啟設定檢查已儲存的註冊資訊。驗證完成前，房間內容會保持隱私。"))
                } actions: {
                    Button(cabinText("Settings", "設定", "设置", "設定")) {
                        guard !room.registrationAvailable else { return }
                        room.present(.settings)
                    }
                        .accessibilityIdentifier("room.settings")
                }
            }
        }
        .disabled(shielded)
        .accessibilityHidden(shielded)
        .overlay { if shielded { PrivacyShade() } }
        .safeAreaInset(edge: .top, spacing: 0) {
            if phase == .active, room.showRestore, room.brightnessRecovery == .room {
                BrightnessRecoveryButton()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !shielded, let shortcuts = room.shortcuts {
                RoomShortcutBar(entry: shortcuts)
            }
        }
        .tint(CabinPaint.pine)
        .sheet(item: $room.overlay, onDismiss: room.finishDismissal) { route in
            RoomSheet(route: route)
                .disabled(shielded)
                .accessibilityHidden(shielded)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if phase == .active, room.showRestore, room.brightnessRecovery == .approval {
                        BrightnessRecoveryButton()
                    }
                }
                .overlay { if shielded { PrivacyShade() } }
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
            room.clockChanged()
            room.restoreDisplay()
            room.handleIdle()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            room.now = Date()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name.NSCalendarDayChanged)) { _ in
            room.now = Date()
            room.reminders.synchronize(force: true)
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
                Label(cabinText("Tap to wake", "タップして起こす", "轻点唤醒", "點一下喚醒"), systemImage: "sunrise")
                    .foregroundStyle(.white.opacity(0.8)).padding(32)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(room.deciding)
        .accessibilityHidden(room.deciding)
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
