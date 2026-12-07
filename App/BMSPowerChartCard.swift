import UIKit

/// 仪表卡片「功率曲线」模式：10 秒线性窗口、±6000W 固定刻度（0W 居中，超界裁剪到边）。
/// 按用户要求：不画坐标轴、网格与说明文字，只渲染青色功率曲线（充/放电同色）+
/// 跟随最新记录点的当前功率数值（青色，附充/放电标记），保留一条 0W 基准横线。
/// 数据断流（超过阈值无新读数）时冻结最后 10 秒曲线并显示「数据丢了」。
enum BMSPowerChartCard {
    static let windowSeconds: TimeInterval = 10
    static let scaleWatts = 6000.0
    /// 曲线重绘节流间隔（秒）
    static let updateInterval: TimeInterval = 0.5
    /// 判定数据断流的阈值：蚂蚁前台 0.25 秒轮询、后台约 3 秒，取 4 秒兜底
    static let staleThreshold: TimeInterval = 4
    static let bitmapSize = CGSize(width: 640, height: 150)

    /// 设置开关持久化（默认开启；关闭后回退到原文本卡片）
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "bmsCardPowerChart") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "bmsCardPowerChart") }
    }

    /// ANT stateCode → 充/放电标记（仅区分这两个方向；其余状态不显示标记）
    static func stateLabel(_ code: Int) -> String? {
        switch code {
        case 2: "充电"
        case 4: "放电"
        default: nil
        }
    }

    /// 功率样本环形缓冲 + 位图渲染。主线程访问。
    final class Store {
        private var samples: [(t: TimeInterval, w: Int)] = []
        private var lastRenderAt: TimeInterval = -.infinity
        private(set) var latestPower: Int?
        private(set) var latestState: String?
        private var lastSampleAt: TimeInterval = -.infinity

        func record(_ power: Int, state: String?, at time: TimeInterval) {
            samples.append((time, power))
            latestPower = power
            latestState = state
            lastSampleAt = time
            let cutoff = time - windowSeconds - 1
            while let first = samples.first, first.t < cutoff { samples.removeFirst() }
        }

        func clear() {
            samples.removeAll()
            latestPower = nil
            latestState = nil
            lastSampleAt = -.infinity
            lastRenderAt = -.infinity
        }

        /// true = 距上次渲染已到 0.5 秒节流点，需要重绘
        func shouldRender(at time: TimeInterval) -> Bool {
            guard time - lastRenderAt >= updateInterval else { return false }
            lastRenderAt = time
            return true
        }

        /// 渲染卡片位图：黑色圆角底 + 0W 基准线 + 青色功率曲线 + 跟随最新点的数值文字。
        /// 数据断流时窗口冻结在最后一次读数，并追加「数据丢了」提示。
        func render(asOf time: TimeInterval, background: ANTBMSCardConfiguration.Background) -> CGImage? {
            let size = bitmapSize
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let cardRect = CGRect(origin: .zero, size: size)
            let stale = lastSampleAt.isFinite && (time - lastSampleAt > staleThreshold)
            // 断流时冻结窗口：以最后一次读数时刻为「现在」，曲线不再右移
            let effectiveNow = stale ? lastSampleAt : time
            let cutoff = effectiveNow - windowSeconds
            let points = samples.filter { $0.t >= cutoff }
            return UIGraphicsImageRenderer(size: size, format: format).image { _ in
                UIColor.black.withAlphaComponent(background.opacity).setFill()
                UIBezierPath(roundedRect: cardRect, cornerRadius: 16).addClip()
                UIBezierPath(roundedRect: cardRect, cornerRadius: 16).fill()
                let inset: CGFloat = 10
                let plotRect = cardRect.insetBy(dx: inset, dy: inset)
                // 0W 基准横线（不带文字标注）
                let zeroLine = UIBezierPath()
                zeroLine.move(to: CGPoint(x: plotRect.minX, y: plotRect.midY))
                zeroLine.addLine(to: CGPoint(x: plotRect.maxX, y: plotRect.midY))
                UIColor.white.withAlphaComponent(0.3).setStroke()
                zeroLine.lineWidth = 1
                zeroLine.stroke()
                func x(_ t: TimeInterval) -> CGFloat {
                    plotRect.minX + CGFloat((t - cutoff) / windowSeconds) * plotRect.width
                }
                func y(_ watts: Double) -> CGFloat {
                    // 超出 ±6000W 裁剪到边，刻度恒定，曲线可比较
                    let clamped = min(scaleWatts, max(-scaleWatts, watts))
                    return plotRect.midY - CGFloat(clamped / scaleWatts) * (plotRect.height / 2)
                }
                if points.count >= 2 {
                    let path = UIBezierPath()
                    var previous: (t: TimeInterval, w: Int)?
                    for sample in points {
                        let position = CGPoint(x: x(sample.t), y: y(Double(sample.w)))
                        if previous == nil { path.move(to: position) }
                        else { path.addLine(to: position) }
                        previous = sample
                    }
                    UIColor.systemTeal.setStroke()
                    path.lineWidth = 3
                    path.lineJoinStyle = .round
                    path.lineCapStyle = .round
                    path.stroke()
                }
                // 当前功率数值：跟随最新记录点（贴点避让，防止越界），青色 + 充/放电标记
                if let latest = latestPower {
                    let headTime = points.last?.t ?? effectiveNow
                    let head = CGPoint(x: x(headTime), y: y(Double(latest)))
                    var text = "\(latest) W"
                    if let state = latestState { text += " " + state }
                    let string = text as NSString
                    let font = UIFont.monospacedDigitSystemFont(ofSize: 32, weight: .semibold)
                    let textSize = string.size(withAttributes: [.font: font])
                    var origin = CGPoint(x: head.x + 12, y: head.y - textSize.height - 6)
                    if origin.x + textSize.width > cardRect.maxX - 8 {
                        origin.x = head.x - textSize.width - 12
                    }
                    origin.x = min(max(8, origin.x), cardRect.maxX - textSize.width - 8)
                    origin.y = min(max(8, origin.y), cardRect.maxY - textSize.height - 8)
                    string.draw(at: origin, withAttributes: [.font: font, .foregroundColor: UIColor.systemTeal])
                    UIColor.systemTeal.setFill()
                    UIBezierPath(ovalIn: CGRect(x: head.x - 3, y: head.y - 3, width: 6, height: 6)).fill()
                }
                if stale {
                    let note = "数据丢了" as NSString
                    let font = UIFont.systemFont(ofSize: 26, weight: .semibold)
                    let noteSize = note.size(withAttributes: [.font: font])
                    note.draw(at: CGPoint(x: (cardRect.width - noteSize.width) / 2,
                                          y: cardRect.maxY - noteSize.height - 14),
                              withAttributes: [.font: font, .foregroundColor: UIColor.systemOrange])
                }
            }.cgImage
        }
    }
}
