#if os(iOS)
import CoreBluetooth
import SwiftUI
import UIKit

extension MeterIssue {
    func settingsDelay(duringCall: Bool, in language: CabinLanguage = .current) -> String? {
        guard offersSettings, duringCall else { return nil }
        return language.select(
            "Bluetooth access was denied. You can open iPad Settings here after all calls end. If audio stays paused, check your iPhone before manually releasing the pause in Phone settings.",
            "Bluetoothの使用が許可されていません。すべての通話が終わると、ここからiPadの設定を開けます。音声の一時停止が続く場合は、iPhoneで終話を確認してから「スマートフォン」で手動で解除してください。",
            "未获准使用蓝牙。所有通话结束后，才能从这里打开 iPad 设置。如果音频仍处于暂停状态，请先在 iPhone 上确认通话已结束，再到“手机”设置中手动解除暂停。",
            "未獲准使用藍牙。所有通話結束後，才能從這裡開啟 iPad 設定。若音訊仍處於暫停狀態，請先在 iPhone 上確認通話已結束，再到「手機」設定中手動解除暫停。")
    }

    var explanation: String {
        switch self {
        case .bluetooth(let issue):
            return issue.explanation(on: .iPad)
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
                search
                if meter.scanning {
                    ProgressView(cabinText("Searching nearby…", "周辺の機器を検索中…", "正在搜索附近设备…", "正在搜尋附近裝置…"))
                } else {
                    Button(meter.options.isEmpty
                           ? cabinText("Find a light sensor", "照度センサーを探す", "查找光照传感器", "尋找照度感測器")
                           : cabinText("Search from the beginning", "最初から探し直す", "从头重新搜索", "從頭重新搜尋")) {
                        meter.scan(phone)
                    }
                    .disabled(!phone.canConfigure)
                    .accessibilityIdentifier("meter.find")
                    if meter.hasMore {
                        Text(cabinText("More than 32 matches. Search again by name or scan for the next group. Keep your sensor nearby.",
                                       "候補が32台を超えました。センサーを近くに置き、機器名で絞り込んで探し直すか、次の候補を検索してください。",
                                       "匹配的设备超过 32 台。请将传感器放在附近，按设备名称重新搜索或搜索下一组。",
                                       "相符的裝置超過 32 部。請將感測器放在附近，依裝置名稱重新搜尋或搜尋下一組。"))
                            .font(.footnote)
                            .accessibilityIdentifier("meter.limit")
                        Button(cabinText("Scan for the next group", "次の候補を検索", "搜索下一组", "搜尋下一組")) {
                            meter.scan(phone, nextPage: true)
                        }
                        .disabled(!phone.canConfigure)
                        .accessibilityIdentifier("meter.next")
                    }
                }
                // Once full, a page can change until discovery ends.
                if !meter.options.isEmpty && !(meter.scanning && meter.hasMore) {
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
            if meter.scanning || meter.testing || !meter.options.isEmpty || !meter.filter.isEmpty || meter.review != nil {
                Button(cabinText("Close sensor test", "センサーの確認を終了", "关闭传感器测试", "結束感測器測試"),
                       role: .cancel) { meter.dismiss() }
                    .accessibilityIdentifier("meter.cancel")
            }
            if let failure = meter.visibleFailure(for: CBManager.authorization) {
                if failure == .missing && !meter.filter.isEmpty {
                    Text(cabinText("No matches. Try part of the device name or clear the filter and scan again.",
                                   "候補が見つかりません。機器名の一部を入力するか、絞り込みを消して探し直してください。",
                                   "没有匹配的设备。请输入部分设备名称或清空筛选条件后重新搜索。",
                                   "找不到相符的裝置。請輸入部分裝置名稱或清除篩選條件，再重新搜尋。"))
                        .font(.footnote)
                } else {
                    Text(failure.settingsDelay(duringCall: phone.callInProgress) ?? failure.explanation)
                        .font(.footnote)
                }
                if failure.offersSettings {
                    Button(cabinText("Open iPad Settings", "iPadの設定を開く", "打开 iPad 设置", "開啟 iPad 設定")) {
                        guard meter.canOpenSettings(for: CBManager.authorization, in: phone),
                              let url = URL(string: UIApplication.openSettingsURLString) else { return }
                        openURL(url)
                    }
                    .disabled(!meter.canOpenSettings(for: CBManager.authorization, in: phone))
                    .accessibilityIdentifier("meter.openSettings")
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

    private var search: some View {
        let label = cabinText("Device name or last 6 ID characters (optional)", "機器名または識別子の末尾6文字（任意）",
                              "设备名称或标识符最后 6 位（可选）", "裝置名稱或識別碼末 6 碼（選填）")
        return TextField(label, text: Binding(get: { meter.filter }, set: { meter.setFilter($0, in: phone) }))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .submitLabel(.search)
            .onSubmit { meter.scan(phone) }
            .disabled(!phone.canConfigure || meter.scanning)
            .privacySensitive()
            .accessibilityLabel(label)
            .accessibilityIdentifier("meter.filter")
    }

    private var changeNotice: String {
        cabinText("Changing the selection clears prior sensor readings and any ongoing brightness sharing permission. Screen brightness and iPhone proximity records are kept.",
                  "センサーの登録を変更すると、以前の照度と明るさの継続共有許可を消去します。画面の明るさとiPhoneの近さの記録は残します。",
                  "更改选择会删除旧的照度读数并取消亮度的持续共享许可。屏幕亮度和 iPhone 远近记录将保留。",
                  "變更選擇會刪除先前的照度讀數並取消亮度的持續分享許可。螢幕亮度與 iPhone 遠近記錄會保留。")
    }
}
#endif
