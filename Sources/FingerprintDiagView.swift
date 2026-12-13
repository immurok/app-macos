import SwiftUI
import AppKit
import FirmwareUpdateKit

// 指纹调试页：打开期间设备进入诊断模式（固件 1.9.5+），每次触摸把结局报上来
//（哪一步失败、命中的槽位、分数、耗时），这里统计成功率并给出失败原因分布。
// 目的是查清个别用户识别率低到底是采图、模板还是门槛的问题。
// 诊断模式下设备不发解锁通知，长按通知也只在这里显示，不锁屏。

// MARK: - View Model

@MainActor
final class FingerprintDiagViewModel: ObservableObject {

    enum Kind: String {
        case match, belowFloor, noMatch, imageMessy, imageSmall, noImage, noFinger, longPress
        /// 命中之后设备让模组做的一次自学习比对（固件 1.9.6+）。不算一次触摸。
        /// learn = 模组比对完并给了分数；learnTimeout = 命令发了但模组没在时限内
        /// 应答（多半是手指已经抬起），设备已取消；learnNoMatch = 模组说这一帧
        /// 对不上；learnError = 其它确认码。
        case learn, learnTimeout, learnNoMatch, learnError

        var isLearn: Bool {
            self == .learn || self == .learnTimeout || self == .learnNoMatch || self == .learnError
        }
        var isTouch: Bool { self != .longPress && !isLearn }
        /// 失败发生在采图阶段（手指/传感器状况），而不是比对阶段
        var isImageProblem: Bool {
            self == .imageMessy || self == .imageSmall || self == .noImage || self == .noFinger
        }
        var titleKey: String { "diag.kind.\(rawValue)" }
        var color: Color {
            switch self {
            case .match: return .green
            case .longPress, .learn, .learnTimeout, .learnNoMatch, .learnError: return .secondary
            case .belowFloor, .noMatch: return .red
            default: return .orange
            }
        }
    }

    struct Record: Identifiable {
        let id = UUID()
        let date: Date
        let kind: Kind
        let slot: Int?
        let score: Int?
        let elapsedMs: Int?
        /// 模组确认码，只有自学习那几种记录带（报告里用来分清超时和没对上）
        var ack: UInt8? = nil
    }

    struct SlotStat: Identifiable {
        let slot: Int
        let hits: Int
        let minScore: Int
        let avgScore: Int
        let maxScore: Int
        var id: Int { slot }
    }

    enum State { case starting, running, unsupported, disconnected }

    /// 固件侧的二次分数门槛，只用于界面标注。默认 150；用户打开「提高识别度」
    /// 后是 100（固件 1.9.6+，打开调试页时向设备查一次）。
    static let defaultScoreFloor = 150
    static let relaxedScoreFloor = 100
    @Published private(set) var scoreFloor = FingerprintDiagViewModel.defaultScoreFloor
    /// 分数条的满刻度。R559S 的分数大致在 0–400。
    static let scoreScale = 400
    static let minFirmware = FirmwareVersion("1.9.5")!
    private static let minTouchesForAdvice = 10

    @Published private(set) var records: [Record] = []
    @Published private(set) var state: State = .starting

    private let bleManager = BLEManager.shared
    private var keepAlive: Timer?
    private var active = false

    // MARK: Lifecycle

    func start() {
        guard !active else { return }
        active = true
        state = .starting
        bleManager.onFingerprintDiag = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        bleManager.onDiagLongPress = { [weak self] in
            Task { @MainActor in self?.append(.longPress, slot: nil, score: nil, ms: nil) }
        }
        bleManager.getFingerprintRelaxed { [weak self] relaxed in
            Task { @MainActor in
                self?.scoreFloor = relaxed == true ? Self.relaxedScoreFloor : Self.defaultScoreFloor
            }
        }
        renew()
        // 设备侧 60 秒自动失效，20 秒续一次；断连重连后也靠它重新打开。
        keepAlive = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.renew() }
        }
    }

    func stop() {
        guard active else { return }
        active = false
        keepAlive?.invalidate()
        keepAlive = nil
        bleManager.setFingerprintDiag(false)
        bleManager.onFingerprintDiag = nil
        bleManager.onDiagLongPress = nil
    }

    func clear() { records.removeAll() }

    private func renew() {
        guard bleManager.deviceState.isConnected else {
            state = .disconnected
            return
        }
        bleManager.setFingerprintDiag(true) { [weak self] ok in
            guard let self, self.active else { return }
            if ok {
                self.state = .running
            } else if !self.bleManager.deviceState.isConnected {
                self.state = .disconnected
            } else if self.state != .running {
                // 已经跑起来之后的一次续期失败多半是命令超时，不当成「固件不支持」。
                self.state = .unsupported
            }
        }
    }

    private func handle(_ event: FingerprintDiagEvent) {
        switch event.outcome {
        case .match:
            append(.match, slot: event.slot, score: event.score, ms: event.elapsedMs)
        case .belowFloor:
            append(.belowFloor, slot: event.slot, score: event.score, ms: event.elapsedMs)
        case .noMatch:
            append(.noMatch, slot: nil, score: nil, ms: event.elapsedMs)
        case .noImage:
            // ack 是模组最后一次提特征失败的确认码：0x06 图像太乱，0x07 面积太小
            let kind: Kind = event.ack == 0x06 ? .imageMessy : (event.ack == 0x07 ? .imageSmall : .noImage)
            append(kind, slot: nil, score: nil, ms: event.elapsedMs)
        case .noFinger:
            append(.noFinger, slot: nil, score: nil, ms: event.elapsedMs)
        case .learn:
            // ack 0 = 模组完成了比对并给了分数；其它 = 没比上或没应答（手指已抬起）
            // 0xFF 是设备自己填的：等到时限模组也没应答。0x08 / 0x09 是模组的
            // 「不匹配 / 没搜到」。
            switch event.ack {
            case 0x00: append(.learn, slot: event.slot, score: event.score, ms: nil, ack: event.ack)
            case 0xFF: append(.learnTimeout, slot: nil, score: nil, ms: nil, ack: event.ack)
            case 0x08, 0x09: append(.learnNoMatch, slot: nil, score: nil, ms: nil, ack: event.ack)
            default: append(.learnError, slot: nil, score: nil, ms: nil, ack: event.ack)
            }
        }
    }

    private func append(_ kind: Kind, slot: Int?, score: Int?, ms: Int?, ack: UInt8? = nil) {
        records.insert(Record(date: Date(), kind: kind, slot: slot, score: score, elapsedMs: ms, ack: ack), at: 0)
        if records.count > 500 { records.removeLast(records.count - 500) }
    }

    // MARK: Stats

    var touches: [Record] { records.filter { $0.kind.isTouch } }
    var matches: [Record] { records.filter { $0.kind == .match } }

    /// 成功率，不算「触摸太短」（手指没停住，传感器没采到图，谈不上认没认出）。
    var successRate: Int? {
        let total = touches.filter { $0.kind != .noFinger }.count
        return total == 0 ? nil : Int((Double(matches.count) / Double(total) * 100).rounded())
    }

    /// 成功率，「触摸太短」也算失败。
    var successRateAll: Int? {
        let total = touches.count
        return total == 0 ? nil : Int((Double(matches.count) / Double(total) * 100).rounded())
    }

    var averageScore: Int? {
        let scores = matches.compactMap(\.score)
        return scores.isEmpty ? nil : scores.reduce(0, +) / scores.count
    }

    var averageMatchMs: Int? {
        let times = matches.compactMap(\.elapsedMs)
        return times.isEmpty ? nil : times.reduce(0, +) / times.count
    }

    /// 模组认出来的每个槽位的分数分布（含分数没过线的那些）
    var slotStats: [SlotStat] {
        let scored = records.filter { $0.kind.isTouch && $0.slot != nil && $0.score != nil }
        return Dictionary(grouping: scored, by: { $0.slot! }).map { slot, items in
            let scores = items.compactMap(\.score)
            return SlotStat(slot: slot, hits: scores.count, minScore: scores.min() ?? 0,
                            avgScore: scores.reduce(0, +) / max(scores.count, 1), maxScore: scores.max() ?? 0)
        }.sorted { $0.slot < $1.slot }
    }

    var failureCounts: [(kind: Kind, count: Int)] {
        let failed = touches.filter { $0.kind != .match }
        return Dictionary(grouping: failed, by: \.kind)
            .map { (kind: $0.key, count: $0.value.count) }
            .sorted { $0.count > $1.count }
    }

    var adviceKey: String {
        let total = touches.count
        guard total >= Self.minTouchesForAdvice, let rate = successRate else { return "diag.advice.more" }
        if rate >= 90 { return "diag.advice.good" }
        let failed = touches.filter { $0.kind != .match }
        let imageFailures = failed.filter { $0.kind.isImageProblem }.count
        return imageFailures * 2 >= failed.count ? "diag.advice.image" : "diag.advice.template"
    }

    // MARK: Report

    /// 给客服的纯文本报告。只带槽位编号，不带用户给指纹起的名字。
    func report() -> String {
        let info = Bundle.main.infoDictionary
        let app = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        var lines = [
            "immurok fingerprint test",
            "app \(app) / firmware \(bleManager.firmwareVersion ?? "?") / macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "touches \(touches.count), matched \(matches.count)"
                + (successRate.map { " (\($0)% excluding too-short touches" } ?? " (-")
                + (successRateAll.map { ", \($0)% of all touches)" } ?? ")"),
            "avg score \(averageScore.map(String.init) ?? "-"), avg match time \(averageMatchMs.map { "\($0) ms" } ?? "-"), score floor \(scoreFloor)",
        ]
        for stat in slotStats {
            lines.append("slot \(stat.slot): hits \(stat.hits), score min/avg/max \(stat.minScore)/\(stat.avgScore)/\(stat.maxScore)")
        }
        for failure in failureCounts {
            lines.append("\(failure.kind.rawValue): \(failure.count)")
        }
        // 自学习单列：它不算触摸，也不算失败
        let learns = records.filter { $0.kind.isLearn }
        if !learns.isEmpty {
            let scores = learns.filter { $0.kind == .learn }.compactMap(\.score)
            var line = "learn: \(scores.count) scored"
            if !scores.isEmpty { line += " (avg \(scores.reduce(0, +) / scores.count))" }
            for kind in [Kind.learnTimeout, .learnNoMatch, .learnError] {
                let n = learns.filter { $0.kind == kind }.count
                if n > 0 { line += ", \(kind.rawValue) \(n)" }
            }
            lines.append(line)
        }
        lines.append("--")
        for record in records.reversed() {
            var line = "\(formatter.string(from: record.date)) \(record.kind.rawValue)"
            if let slot = record.slot { line += " slot=\(slot)" }
            if let score = record.score { line += " score=\(score)" }
            if let ms = record.elapsedMs { line += " \(ms)ms" }
            if let ack = record.ack, ack != 0 { line += String(format: " ack=0x%02x", ack) }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Sheet

struct FingerprintDiagSheet: View {
    @StateObject private var model = FingerprintDiagViewModel()
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    /// 槽位 → 显示名（来自指纹页的命名）
    let slotName: (Int) -> String

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("diag.title".localized).font(.headline)
                Text("diag.subtitle".localized)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 设备上的灯色含义，对照着看每次触摸走到了哪一步
            HStack(spacing: 10) {
                Text("diag.legend".localized)
                    .font(.caption)
                    .foregroundColor(.secondary)
                LEDLegendView()
                Spacer(minLength: 0)
            }

            if let notice = stateNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundColor(.orange)
            }

            HStack(spacing: 10) {
                statTile("diag.stat.touches", "\(model.touches.count)")
                statTile("diag.stat.rate", model.successRate.map { "\($0)%" } ?? "-", tint: rateTint,
                         minor: model.successRateAll.map { "/\($0)%" })
                    .help("diag.stat.rate.help".localized)
                statTile("diag.stat.score", model.averageScore.map(String.init) ?? "-")
                statTile("diag.stat.time", model.averageMatchMs.map { "\($0) ms" } ?? "-")
            }

            Text(model.adviceKey.localized)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))

            HStack(alignment: .top, spacing: 12) {
                panel("diag.slots".localized(model.scoreFloor)) {
                    if model.slotStats.isEmpty {
                        emptyText("diag.slots.empty")
                    } else {
                        ForEach(model.slotStats) { stat in
                            HStack {
                                Text(slotName(stat.slot)).lineLimit(1)
                                Spacer()
                                Text("diag.slots.hits".localized(stat.hits)).foregroundColor(.secondary)
                                Text("\(stat.minScore) / \(stat.avgScore) / \(stat.maxScore)")
                                    .monospacedDigit()
                                    .foregroundColor(stat.minScore < model.scoreFloor ? .red : .primary)
                            }
                        }
                    }
                }
                panel("diag.failures".localized) {
                    if model.failureCounts.isEmpty {
                        emptyText("diag.failures.empty")
                    } else {
                        ForEach(model.failureCounts, id: \.kind) { item in
                            HStack {
                                Circle().fill(item.kind.color).frame(width: 7, height: 7)
                                Text(item.kind.titleKey.localized).lineLimit(1)
                                Spacer()
                                Text("\(item.count)").monospacedDigit()
                            }
                        }
                    }
                }
            }

            panel("diag.log".localized) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        if model.records.isEmpty {
                            emptyText("diag.log.empty")
                        }
                        ForEach(model.records) { record in
                            recordRow(record)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 170)
            }

            HStack {
                Button("diag.clear".localized) { model.clear() }
                    .disabled(model.records.isEmpty)
                Button((copied ? "diag.copied" : "diag.copy").localized) { copyReport() }
                    .disabled(model.records.isEmpty)
                Spacer()
                Button("diag.done".localized) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .font(.callout)
        .padding(20)
        .frame(width: 600)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    // MARK: Pieces

    private var stateNotice: String? {
        switch model.state {
        case .unsupported: return "diag.unsupported".localized
        case .disconnected: return "fingerprint.test.not.connected".localized
        case .starting, .running: return nil
        }
    }

    private var rateTint: Color {
        guard let rate = model.successRate, model.touches.count >= 5 else { return .primary }
        return rate >= 90 ? .green : (rate >= 70 ? .orange : .red)
    }

    private func statTile(_ key: String, _ value: String, tint: Color = .primary, minor: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(key.localized).font(.caption).foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(value).font(.title2.weight(.semibold)).monospacedDigit().foregroundColor(tint)
                if let minor {
                    Text(minor).font(.caption).monospacedDigit().foregroundColor(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }

    private func panel<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 5) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func emptyText(_ key: String) -> some View {
        Text(key.localized).foregroundColor(.secondary)
    }

    private func recordRow(_ record: FingerprintDiagViewModel.Record) -> some View {
        HStack(spacing: 8) {
            Text(Self.timeFormatter.string(from: record.date))
                .monospacedDigit()
                .foregroundColor(.secondary)
            Circle().fill(record.kind.color).frame(width: 7, height: 7)
            // 长按这一行带一句抬指提示，比别的长；它没有槽位和分数，整行都给它。
            let wide = record.kind == .longPress
            Text(record.kind.titleKey.localized)
                .foregroundColor(record.kind.isTouch ? .primary : .secondary)
                .frame(width: wide ? nil : 150, alignment: .leading)
                .lineLimit(1)
                .layoutPriority(wide ? 1 : 0)
            if !wide {
                Text(record.slot.map(slotName) ?? "")
                    .frame(width: 110, alignment: .leading)
                    .lineLimit(1)
            }
            if let score = record.score {
                scoreBar(score)
                Text("\(score)").monospacedDigit().frame(width: 34, alignment: .trailing)
            } else {
                Spacer()
            }
            Text(record.elapsedMs.map { "\($0) ms" } ?? "")
                .monospacedDigit()
                .foregroundColor(.secondary)
                .frame(width: 62, alignment: .trailing)
        }
        .font(.caption)
    }

    /// 分数条，竖线是固件的过线分数
    private func scoreBar(_ score: Int) -> some View {
        GeometryReader { geo in
            let scale = Double(FingerprintDiagViewModel.scoreScale)
            let fill = min(Double(score) / scale, 1) * geo.size.width
            let floorX = Double(model.scoreFloor) / scale * geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(score >= model.scoreFloor ? Color.green : Color.red)
                    .frame(width: max(fill, 2))
                Rectangle().fill(Color.primary.opacity(0.5)).frame(width: 1).offset(x: floorX)
            }
        }
        .frame(height: 5)
        .frame(maxWidth: .infinity)
    }

    private func copyReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.report(), forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}
