#if os(iOS)
import SwiftUI
import UIKit

extension MeterIssue {
    var explanation: String {
        switch self {
        case .permission:
            return cabinText("Allow Bluetooth access in iPad Settings, then search again.",
                             "iPadの設定でBluetoothを許可し、もう一度探してください。",
                             "请在 iPad 设置中允许使用蓝牙，然后重新搜索。", "請在 iPad 設定中允許使用藍牙，再重新搜尋。")
        case .off:
            return cabinText("Turn on Bluetooth and search again.", "Bluetoothをオンにして探し直してください。",
                             "请打开蓝牙后重新搜索。", "請開啟藍牙後重新搜尋。")
        case .busy:
            return cabinText("This device is in use. Try again later or choose another light sensor.",
                             "この機器は使用中です。時間をおいて試すか、別の照度センサーを選んでください。",
                             "此设备正在使用中。请稍后再试，或选择其他光照传感器。",
                             "此裝置正在使用中。請稍後再試，或選擇其他照度感測器。")
        case .unsupported:
            return cabinText("Bluetooth or a readable Illuminance characteristic is unavailable.",
                             "Bluetoothまたは読み取り可能な標準照度特性を利用できません。",
                             "蓝牙或可读取的标准照度特征不可用。", "無法使用藍牙或可讀取的標準照度特徵。")
        case .missing, .timeout, .disconnected:
            return cabinText("Couldn’t reach the sensor. Keep it nearby and available to connect, then search again.",
                             "センサーに接続できません。近くで接続できる状態にして、探し直してください。",
                             "无法连接传感器。请确保其在附近且可连接，然后重新搜索。",
                             "無法連接感測器。請確認它在附近且可連接，然後重新搜尋。")
        case .ambiguous:
            return cabinText("This device has multiple light readings. Choose one with a single readable Illuminance characteristic.",
                             "照度の読み取り先が複数あります。読み取り可能な標準照度特性が1つだけの機器を選んでください。",
                             "该设备提供多个照度读数。请选择只有一个可读取标准照度特征的设备。",
                             "此裝置提供多個照度讀數。請選擇只有一個可讀取標準照度特徵的裝置。")
        case .invalid:
            return cabinText("No valid reading. Check the sensor and try again.", "照度を取得できません。センサーを確認して再試行してください。",
                             "未获得有效读数。请检查传感器后重试。", "未取得有效讀數。請檢查感測器後再試。")
        case .expired:
            return cabinText("Test expired. Read the sensor again.", "テストの有効期限が切れました。もう一度測定してください。",
                             "测试已过期。请重新测量。", "測試已過期。請重新測量。")
        }
    }
}

struct LightMeterSettings: View {
    @ObservedObject var phone: MusePhone
    @ObservedObject var meter: LightMeterSetup
    @Environment(\.openURL) private var openURL
    @State private var removing: UUID?

    private var forgetTitle: String {
        cabinText("Forget sensor", "センサーの登録を解除", "移除传感器", "移除感測器")
    }

    var body: some View {
        Section {
            Text(cabinText("Use a separate Bluetooth LE light sensor. It must offer one readable standard Illuminance characteristic (0x2AFB). Lux describes the light at that sensor, which may differ from the light at this iPad.",
                           "外部のBluetooth LE照度センサーを使います。読み取り可能な標準照度特性（0x2AFB）が1つある機器に対応します。照度はセンサーを置いた場所の値で、このiPadの周囲とは異なる場合があります。",
                           "可使用单独的蓝牙低功耗光照传感器。设备必须提供一个可读取的标准照度特征（0x2AFB）。照度为传感器所在位置的实测值，可能与 iPad 周围不同。",
                           "可使用獨立的低耗電藍牙照度感測器。裝置須提供一個可讀取的標準照度特徵（0x2AFB）。照度是感測器所在位置的實測值，可能與 iPad 周圍不同。"))
                .font(.footnote).foregroundStyle(.secondary)
            if let id = phone.archive.lightSensor {
                LabeledContent(cabinText("Selected sensor", "選択中のセンサー", "已选传感器", "所選感測器"),
                               value: String(id.uuidString.suffix(6)))
                    .accessibilityIdentifier("meter.selected")
                Button(cabinText("Measure again", "もう一度測定", "重新测量", "重新測量")) {
                    guard phone.archive.lightSensor == id else { return }
                    meter.test(MeterOption(id: id, advertised: nil), in: phone)
                }
                .disabled(!phone.canConfigure || meter.testing)
                .accessibilityIdentifier("meter.measure")
                Button(forgetTitle, role: .destructive) { removing = id }
                    .disabled(!phone.canReduceAccess)
                    .accessibilityIdentifier("meter.forget")
                    .confirmationDialog(forgetTitle, isPresented: Binding(
                        get: { removing == id }, set: { if !$0 { removing = nil } }
                    ), titleVisibility: .visible) {
                        Button(forgetTitle, role: .destructive) { meter.forget(id, in: phone) }
                        Button(cabinText("Cancel", "キャンセル", "取消", "取消"), role: .cancel) {}
                    } message: {
                        Text(changeNotice)
                    }
            }
            if let test = meter.review {
                let value = test.amount.lux.formatted(.number.precision(.fractionLength(0...2))) + " lx"
                LabeledContent(cabinText("Test reading at the sensor", "センサー設置場所の測定結果",
                                         "传感器所在位置的测试读数", "感測器所在位置的測試讀數"), value: value)
                    .accessibilityIdentifier("meter.reading")
                Text(verbatim: test.option.label).font(.subheadline).privacySensitive()
                if phone.archive.lightSensor != test.option.id {
                    Text(changeNotice).font(.footnote).foregroundStyle(.secondary)
                    Button(cabinText("Use this light sensor", "この照度センサーを使う", "使用此光照传感器", "使用此照度感測器")) {
                        meter.use(test.id, in: phone)
                    }
                    .disabled(!phone.canConfigure)
                    .accessibilityIdentifier("meter.use")
                }
            } else if meter.testing {
                ProgressView(cabinText("Testing sensor…", "センサーを確認中…", "正在测试传感器…", "正在測試感測器…"))
            } else {
                if meter.scanning {
                    ProgressView(cabinText("Searching nearby…", "周辺の機器を検索中…", "正在搜索附近设备…", "正在搜尋附近裝置…"))
                } else {
                    Button(cabinText("Find a light sensor", "照度センサーを探す", "查找光照传感器", "尋找照度感測器")) {
                        meter.scan(phone)
                    }
                    .disabled(!phone.canConfigure)
                    .accessibilityIdentifier("meter.find")
                }
                if !meter.options.isEmpty {
                    Text(cabinText("Nearby devices are unverified. Choose only your light sensor to connect and test it.",
                                   "対応状況は未確認です。近くの機器からご自身の照度センサーだけを選んで接続し、測定してください。",
                                   "附近的设备尚未验证。请仅选择自己的光照传感器进行连接和测试。",
                                   "附近的裝置尚未驗證。請只選擇自己的照度感測器進行連接和測試。"))
                        .font(.footnote)
                    ForEach(meter.options) { option in
                        Button { meter.test(option, in: phone) } label: {
                            Text(verbatim: option.label).frame(minHeight: 44)
                        }
                        .privacySensitive()
                        .disabled(!phone.canConfigure)
                    }
                }
            }
            if meter.scanning || meter.testing || !meter.options.isEmpty || meter.review != nil {
                Button(cabinText("Close sensor test", "センサーの確認を終了", "关闭传感器测试", "結束感測器測試"),
                       role: .cancel) { meter.dismiss() }
                    .accessibilityIdentifier("meter.cancel")
            }
            if let failure = meter.failure {
                Text(failure.explanation).font(.footnote)
                if failure == .permission {
                    Button(cabinText("Open iPad Settings", "iPadの設定を開く", "打开 iPad 设置", "開啟 iPad 設定")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }
        } header: {
            Text(cabinText("External light sensor", "外部照度センサー", "外部光照传感器", "外接照度感測器"))
        } footer: {
            Text(cabinText("Tests stay on this iPad. Once selected, the sensor is read for enabled logging and approved requests. Sharing requires separate permission. Missing readings stay blank. No camera or iPhone is required.",
                           "テストはこのiPad内だけで行います。登録後は記録をオンにしたときと、許可した照会で読み取ります。共有の許可は別です。測定できない欄は空欄です。カメラやiPhoneは不要です。",
                           "测试仅在这台 iPad 上进行。选定后，启用记录或批准查询时才读取。共享需另行许可。缺失的读数留空。无需相机或 iPhone。",
                           "測試只在這部 iPad 上進行。選定後，啟用記錄或核准查詢時才讀取。分享須另外許可。缺少的讀數留空。無需相機或 iPhone。"))
        }
        .onChange(of: phone.callInProgress) { _, busy in if busy { meter.dismiss() } }
        .onChange(of: phone.sessionRevision) { _, _ in removing = nil }
    }

    private var changeNotice: String {
        cabinText("Changing the selection clears prior sensor readings and any ongoing brightness sharing permission. Screen brightness and iPhone proximity records are kept.",
                  "センサーの登録を変更すると、以前の照度と明るさの継続共有許可を消去します。画面の明るさとiPhoneの近さの記録は残します。",
                  "更改选择会删除旧的照度读数并取消亮度的持续共享许可。屏幕亮度和 iPhone 远近记录将保留。",
                  "變更選擇會刪除先前的照度讀數並取消亮度的持續分享許可。螢幕亮度與 iPhone 遠近記錄會保留。")
    }
}
#endif
