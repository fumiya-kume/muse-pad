#if os(iOS)
import Foundation
import SwiftUI
import UIKit

/// The authenticated Link lease owns the admission, credentials, end notice
/// and matching supplemental chat subscription throughout this call.
@MainActor protocol VideoAdmission: AnyObject {
    var threadID: String? { get }
    var onStop: (() -> Void)? { get set }
    func endpoint() async throws -> LinkObject
    func join(offer: Data, cosmos: Bool) async throws -> Data
    func emit(_ event: LinkVoiceEvent)
    func end(_ reason: String?)
}

extension LinkMediaLease: VideoAdmission {}

@MainActor final class MuseVideo: MediaVideoAdapter {
    private weak var bus: RoomBus?
    private var current: VideoConversation?
    private let display = VideoStage()
    private static let supported = VideoOpus.available() && VideoDecoder.available()
    var available: Bool { Self.supported }

    init(bus: RoomBus) { self.bus = bus }

    func open(events: @escaping LinkAudioPort.Events) throws -> any LinkVoiceSession {
        guard let bus, current == nil, available else { throw VideoError.codec }
        let codec = try VideoOpus()
        let reservation = try bus.linkAudio.reserveVideo(events)
        display.still = bus.link.avatar.flatMap { UIImage(contentsOfFile: $0.path) }
        let session = VideoConversation(ticket: reservation, display: display) { endpoint, answer, secrets, receive in
            try VideoTransport(endpoint: endpoint, answer: answer, secrets: secrets,
                               codec: codec, receive: receive)
        }
        session.onFinish = { [weak self, weak session] in
            if self?.current === session { self?.current = nil }
        }
        current = session
        session.start()
        return session
    }

    func surface() -> AnyView {
        AnyView(VideoSurface(stage: display, panel: bus?.panel ?? .center))
    }
}

@MainActor final class VideoConversation: LinkVoiceSession {
    typealias Connect = (VideoEndpoint, VideoAnswer, VideoSecrets, @escaping VideoDelivery) throws -> any VideoStream
    private let ticket: any VideoAdmission
    private let display: VideoStage
    private let connect: Connect
    private var task: Task<Void, Never>?
    private var stream: (any VideoStream)?
    private var stopped = false
    private var ready = false
    private var epoch: UInt64 = 0
    var onFinish: (() -> Void)?

    init(ticket: any VideoAdmission, display: VideoStage, connect: @escaping Connect) {
        self.ticket = ticket
        self.display = display
        self.connect = connect
    }

    func start() {
        guard !stopped, task == nil else { return }
        ticket.onStop = { [weak self] in self?.teardown() }
        task = Task { [weak self] in
            guard let self, !self.stopped else { return }
            do {
                let result = try await self.ticket.endpoint()
                try Task.checkCancellation()
                let endpoint = try VideoEndpoint(result)
                let secrets = VideoSecrets()
                let offer = try secrets.offer(endpoint: endpoint, thread: self.ticket.threadID)
                try Task.checkCancellation()
                let data = try await self.ticket.join(offer: offer, cosmos: endpoint.cosmos)
                try Task.checkCancellation()
                let answer = try VideoAnswer(data)
                let transport = try self.connect(endpoint, answer, secrets) { [weak self] event in
                    self?.handle(event)
                }
                self.stream = transport
                transport.start()
            } catch {
                if !self.stopped { self.ticket.end("video_failed") }
            }
        }
    }

    private func handle(_ event: VideoTransfer) {
        guard !stopped else { return }
        switch event {
        case .ready:
            guard !ready else { return }
            ready = true
            display.connected = true
            ticket.emit(.ready)
        case .audio(let pcm, let epoch):
            guard ready, epoch == self.epoch else { return }
            ticket.emit(.audio(pcm))
        case .picture(let picture):
            if ready { display.image = picture }
        case .failed(let reason):
            ticket.end(reason)
        }
    }

    func send(_ frame: Data) {
        guard ready, !stopped else { return }
        stream?.send(frame)
    }

    func discardInput() {
        guard ready, !stopped else { return }
        stream?.discardInput()
    }

    func interrupt() {
        guard ready, !stopped else { return }
        epoch &+= 1
        stream?.interrupt(epoch)
    }

    func close() {
        if !stopped { ticket.end(nil) }
    }

    private func teardown() {
        guard !stopped else { return }
        stopped = true
        ready = false
        task?.cancel()
        task = nil
        stream?.stop()
        stream = nil
        display.clear()
        onFinish?()
        onFinish = nil
    }
}

@MainActor final class VideoStage: ObservableObject {
    @Published var connected = false
    @Published var image: CGImage?
    @Published var still: UIImage?

    func clear() {
        image = nil
        still = nil
        connected = false
    }
}

private struct VideoSurface: View {
    @ObservedObject var stage: VideoStage
    let panel: RoomPanel

    var body: some View {
        GeometryReader { box in
            let size = box.size
            let side = panel != .center
            let stacked = side && PanoramaFrame.isCompact(width: size.width, height: size.height)
            let short = size.height < 580
            let width = size.width * (stacked ? (short ? 0.72 : 0.46) : (side ? 0.46 : 0.88))
            let height = size.height * (stacked ? (short ? 0.36 : 0.24) : 0.68)
            let x = stacked ? (short ? 0.5 : 0.71) : 0.5 - Double(panel.rawValue) * 0.244
            let y = stacked ? (short ? 0.21 : 0.214) : 0.55
            Group {
                if let frame = stage.image {
                    Image(decorative: frame, scale: 1)
                        .resizable().scaledToFit()
                } else {
                    waiting(edge: min(width, height) * 0.61)
                }
            }
            .frame(width: width, height: height)
            .position(x: size.width * x, y: size.height * y)
        }
    }

    private func waiting(edge: CGFloat) -> some View {
        VStack(spacing: 10) {
            Group {
                if let still = stage.still {
                    Image(uiImage: still).resizable().scaledToFit()
                } else {
                    Image(systemName: "person.crop.circle").resizable().scaledToFit()
                }
            }
            .frame(width: edge, height: edge)
            .clipShape(Circle())
            Text(stage.connected
                 ? cabinText("Audio connected. Waiting for video.", "音声で通話中です。映像を待っています。",
                 "语音已连接。正在等待视频。", "語音已連線。正在等候視訊。")
                 : cabinText("Connecting video…", "ビデオを接続中…",
                 "正在连接视频…", "正在連接視訊…"))
                .multilineTextAlignment(.center)
                .font(.subheadline.weight(.medium))
                .minimumScaleFactor(0.75)
                .lineLimit(3)
        }
        .foregroundStyle(.white)
    }
}
#endif
