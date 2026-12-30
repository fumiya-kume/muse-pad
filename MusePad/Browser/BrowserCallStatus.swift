#if os(iOS)
import SwiftUI
import UIKit

/// Present only what the live media service reports. The browser must not
/// infer an open microphone from the phase or own a second countdown.
struct BrowserCallStatus: Equatable {
    let phase: RoomPhase
    let video: Bool
    let held: Bool
    let microphone: Bool
    let level: Double
    let seconds: Int?

    init?(_ media: RoomMediaState, held: Bool) {
        guard media.inCall else { return nil }
        phase = media.phase
        video = media.video
        self.held = held
        microphone = media.capturing && !held
        level = microphone && media.level.isFinite ? min(1, max(0, media.level)) : 0
        seconds = microphone ? media.countdown.flatMap { (1...5).contains($0) ? $0 : nil } : nil
    }

    var modality: String { video ? cabinText("Video call", "ビデオ通話", "视频通话", "視訊通話") : cabinText("Voice call", "音声通話", "语音通话", "語音通話") }
    var state: String { held ? cabinText("Confirming", "確認中", "正在确认", "正在確認") : phase.title }
    var input: String { microphone ? cabinText("Mic open", "マイク入力中", "麦克风已打开", "麥克風已開啟") : cabinText("Mic paused", "マイク入力停止中", "麦克风已暂停", "麥克風已暫停") }
    var warning: String? {
        guard let seconds else { return nil }
        if seconds == 1 { return cabinText("Call ends in 1 second", "あと1秒で通話終了", "通话将在 1 秒后结束", "通話將在 1 秒後結束") }
        return cabinText("Call ends in \(seconds) seconds", "あと\(seconds)秒で通話終了",
                  "通话将在 \(seconds) 秒后结束", "通話將在 \(seconds) 秒後結束")
    }
    var spoken: String {
        [modality, state, input, warning].compactMap { $0 }.joined(separator: " · ")
    }
}

struct BrowserCallReadout: View {
    let status: BrowserCallStatus
    let compact: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: status.microphone ? "mic.fill" : "mic.slash.fill")
                .font(.system(size: 17, weight: .semibold))
            if compact && status.video {
                Image(systemName: "video.fill").font(.system(size: 16))
            }
            if compact {
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: status.state + " · " + status.input).fixedSize()
                    Text(verbatim: status.state).fixedSize()
                    Text(verbatim: status.state).lineLimit(1).minimumScaleFactor(0.75)
                }
                Spacer(minLength: 0)
            } else {
                Text(verbatim: status.modality + " · " + status.state + " · " + status.input)
                    .fixedSize(horizontal: true, vertical: false)
                if status.microphone {
                    ProgressView(value: status.level).frame(width: 34)
                }
            }
            if let seconds = status.seconds {
                Label(cabinText("\(seconds)s", "\(seconds)秒", "\(seconds) 秒", "\(seconds) 秒"), systemImage: "timer")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(Color(red: 1, green: 0.83, blue: 0.51))
                    .fixedSize()
                    .layoutPriority(2)
                    .accessibilityIdentifier("browser.countdown")
            }
        }
        .font(.subheadline.weight(.medium))
        .frame(minHeight: 24)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: status.spoken))
        .accessibilityIdentifier("browser.callStatus")
        .accessibilityAddTraits(.updatesFrequently)
        .onChange(of: status.seconds, initial: true) { previous, next in
            guard next == 5, let warning = status.warning, UIAccessibility.isVoiceOverRunning else { return }
            UIAccessibility.post(notification: .announcement, argument: warning)
        }
    }
}

struct BrowserVideoRecovery: View {
    let dismiss: () -> Void
    private var guidance: String {
        cabinText("Video unavailable. Close the browser, then choose Voice in Settings › Conversation.",
                  "映像を利用できません。ブラウザを閉じ、設定の「会話」で「音声」を選んでください。",
                  "视频不可用。请关闭浏览器，然后在“设置” › “对话”中选择“语音”。", "視訊無法使用。請關閉瀏覽器，然後在「設定」 › 「對話」中選擇「語音」。")
    }
    private var short: String {
        cabinText("Video unavailable · Settings › Conversation › Voice", "映像なし・設定 › 会話 › 音声",
                  "视频不可用 · 设置 › 对话 › 语音", "視訊無法使用 · 設定 › 對話 › 語音")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "video.slash.fill").font(.system(size: 18))
            ViewThatFits(in: .horizontal) {
                Text(verbatim: guidance).fixedSize()
                Text(verbatim: short).fixedSize()
                ScrollView(.horizontal) {
                    Text(verbatim: short).fixedSize()
                }.scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .font(.callout.weight(.medium))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: guidance))
            .accessibilityIdentifier("browser.videoRecovery")
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(cabinText("Dismiss video guidance", "映像の案内を閉じる", "关闭视频提示", "關閉視訊提示"))
            .accessibilityIdentifier("browser.dismissVideoRecovery")
        }
        .padding(.leading, 10)
        .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .onAppear {
            if UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .announcement, argument: guidance)
            }
        }
    }
}
#endif
