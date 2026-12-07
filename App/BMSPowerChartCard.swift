import UIKit

/// 仪表卡片「功率曲线」模式：10 秒线性窗口、±6000W 固定上限（0W 居中，超界裁剪到边）。
/// 按用户要求：不画坐标轴与说明文字，只渲染青色功率曲线（充/放电同色）+ 一条 0W 基准横线；
/// 实时功率数值固定在卡片左下角（不跟随记录点），窗口滚动与重绘均为 0.5 秒节拍。
/// 数据断流（超过阈值无新读数）时冻结最后 10 秒曲线并显示「数据丢了」。
enum BMSPowerChartCard {
    static let windowSeconds: TimeInterval = 10
    static let scaleWatts = 6000.0
    /// 自适应增益下限：窗口峰值低于它时按峰值×1.25 放大，但不小于该跨度（0W 怠速不至于满屏抖动）
    static let minimumScale: Double = 100
    /// 曲线重绘节流间隔（秒）
    static let updateInterval: TimeInterval = 0.5
    /// 判定数据断流的阈值：蚂蚁前台 0.25 秒轮询、后台约 3 秒，取 4 秒兜底
    static let staleThreshold: TimeInterval = 4
    /// 位图尺寸：宽度为原 640 的三分之二（427），高度不变——显示尺寸同步压缩，视觉高度保持
    static let bitmapSize = CGSize(width: 427, height: 150)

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
        /// 自适应纵向增益的当前值：上限恒为 scaleWatts，小功率窗口自动放大让波纹可见
        private var displayScale: Double = scaleWatts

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
            displayScale = scaleWatts
        }

        /// true = 距上次渲染已到 0.5 秒节流点，需要重绘
        func shouldRender(at time: TimeInterval) -> Bool {
            guard time - lastRenderAt >= updateInterval else { return false }
            lastRenderAt = time
            return true
        }

        /// 渲染卡片位图：黑色圆角底 + 0W 基准横线 + 青色功率曲线 + 左下角固定数值。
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
            // 自适应纵向增益：峰值小（怠速/待机）时放大刻度让波纹可见，上限仍 ±6000W
            let peak = points.map { abs(Double($0.w)) }.max() ?? 0
            let target = min(scaleWatts, max(minimumScale, peak * 1.25))
            displayScale += (target - displayScale) * 0.3
            let scale = max(displayScale, 1)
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
                    // 超出当前刻度裁剪到边；上限恒为 ±6000W，小功率窗口自动放大
                    let clamped = min(scale, max(-scale, watts))
                    return plotRect.midY - CGFloat(clamped / scale) * (plotRect.height / 2)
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
                // 实时功率数值：固定在卡片左下角，不随记录点移动；青色 + 充/放电标记
                if let latest = latestPower {
                    var text = "\(latest) W"
                    if let state = latestState { text += " " + state }
                    let string = text as NSString
                    let font = UIFont.monospacedDigitSystemFont(ofSize: 32, weight: .semibold)
                    let textSize = string.size(withAttributes: [.font: font])
                    let origin = CGPoint(x: 14, y: cardRect.maxY - textSize.height - 12)
                    string.draw(at: origin, withAttributes: [.font: font, .foregroundColor: UIColor.systemTeal])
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
