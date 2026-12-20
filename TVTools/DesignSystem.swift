import SwiftUI
// MARK: - v3 设计系统（tvOS 影院感 + 液态玻璃）
enum DS {
    static let ink = Color(red: 0.02, green: 0.02, blue: 0.05)
    static let cardRadius: CGFloat = 26
    private static let huePalettes: [[Color]] = [
        [.blue, .cyan], [.purple, .pink], [.orange, .red], [.green, .mint],
        [.indigo, .purple], [.teal, .green], [.pink, .orange], [.cyan, .blue],
        [.yellow, .orange], [.mint, .teal]
    ]
    static func hueGradient(_ seed: String) -> LinearGradient {
        let idx = abs(seed.unicodeScalars.reduce(0) { $0 + Int($1.value) }) % huePalettes.count
        return LinearGradient(colors: huePalettes[idx], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct AuroraBackground: View, Equatable {
    // 静态极光：旧版 MeshGradient 9 秒循环漂移让 GPU 一直满载重绘，是卡顿源之一
    var body: some View {
        ZStack {
            DS.ink
            if #available(iOS 18.0, *) {
            MeshGradient(width: 3, height: 3, points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, 0.5], [0.5, 0.45], [1, 0.5],
                [0, 1], [0.5, 1], [1, 1]
            ], colors: [
                Color(red: 0.05, green: 0.10, blue: 0.35), Color(red: 0.16, green: 0.05, blue: 0.38), Color(red: 0.02, green: 0.16, blue: 0.30),
                Color(red: 0.10, green: 0.04, blue: 0.28), Color(red: 0.05, green: 0.22, blue: 0.42), Color(red: 0.28, green: 0.06, blue: 0.30),
                Color(red: 0.02, green: 0.03, blue: 0.10), Color(red: 0.04, green: 0.10, blue: 0.22), Color(red: 0.02, green: 0.02, blue: 0.06)
            ])
            .opacity(0.85)
            } else {
                LinearGradient(colors: [Color(red: 0.08, green: 0.10, blue: 0.32),
                                        Color(red: 0.16, green: 0.06, blue: 0.30),
                                        Color(red: 0.02, green: 0.12, blue: 0.24)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            RadialGradient(colors: [.cyan.opacity(0.20), .clear], center: .topTrailing, startRadius: 0, endRadius: 420)
            RadialGradient(colors: [.purple.opacity(0.18), .clear], center: .bottomLeading, startRadius: 0, endRadius: 460)
        }
        .ignoresSafeArea()
    }
}

struct GlassPanel: ViewModifier {
    var radius: CGFloat = DS.cardRadius
    func body(content: Content) -> some View {
        // 性能：每张卡都挂实时 glassEffect + 大阴影，滚动时 GPU 扛不住（实机变卡）。
        // 卡片改轻量半透明填充+渐变描边，观感接近；真液态玻璃只保留底部标签栏一处。
        content
            .background(
                LinearGradient(colors: [.white.opacity(0.10), .white.opacity(0.05)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.06)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8))
    }
}
extension View { func glassPanel(_ r: CGFloat = DS.cardRadius) -> some View { modifier(GlassPanel(radius: r)) } }

/// 全 App 按钮按压反馈：玻璃高亮、缩放回弹、轻震，松手恢复。
/// 注意不要加扩散圆圈——旧版圆圈逻辑反了，未按时常驻在每个按钮上。
struct LiquidPress: ButtonStyle {
    var cornerRadius: CGFloat = 19
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .background(
                LinearGradient(colors: [.white.opacity(pressed ? 0.38 : 0.0),
                                        .cyan.opacity(pressed ? 0.20 : 0.0),
                                        .purple.opacity(pressed ? 0.16 : 0.0)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(LinearGradient(colors: [.white.opacity(pressed ? 0.85 : 0.18),
                                                    .white.opacity(pressed ? 0.25 : 0.04)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: pressed ? 1.4 : 0.8))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .scaleEffect(pressed ? 0.92 : 1)
            .brightness(pressed ? 0.14 : 0)
            .animation(.spring(response: 0.32, dampingFraction: 0.52), value: pressed)
            .onChange(of: pressed) { _, now in
                if now { UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.6) }
            }
    }
}

struct Pressable: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .brightness(configuration.isPressed ? 0.08 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

struct IconBadge: View {
    let symbol: String
    let colors: [Color]
    var size: CGFloat = 38
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: size * 0.30, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.30, style: .continuous).stroke(.white.opacity(0.35), lineWidth: 0.7))
            .shadow(color: colors.first?.opacity(0.45) ?? .clear, radius: 8, y: 4)
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 21, weight: .bold)).tracking(-0.4)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.white.opacity(0.55)) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PrimaryButton: View {
    let title: String
    var symbol: String? = nil
    var colors: [Color] = [.blue, .cyan]
    var disabled = false
    var darkText = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let symbol { Image(systemName: symbol).font(.system(size: 15, weight: .semibold)) }
                Text(title).font(.system(size: 16, weight: .semibold))
            }
            .foregroundStyle(darkText ? Color.black : Color.white)
            .padding(.horizontal, 20).padding(.vertical, 13)
            .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.35), lineWidth: 0.7))
            .shadow(color: colors.first?.opacity(0.5) ?? .clear, radius: 12, y: 5)
            .opacity(disabled ? 0.4 : 1)
        }
        .buttonStyle(LiquidPress()).disabled(disabled)
    }
}

struct GhostButton: View {
    let title: String
    var symbol: String? = nil
    var disabled = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).font(.system(size: 14, weight: .semibold)) }
                Text(title).font(.system(size: 15, weight: .medium))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .opacity(disabled ? 0.4 : 1)
        }
        .glassPanel(20)
        .buttonStyle(LiquidPress()).disabled(disabled)
    }
}

struct GlassField: View {
    let placeholder: String
    @Binding var text: String
    var symbol = "magnifyingglass"
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).foregroundStyle(.white.opacity(0.55))
            TextField(placeholder, text: $text)
                .autocapitalization(.none).disableAutocorrection(true)
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 15).padding(.vertical, 13)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(.white.opacity(0.14), lineWidth: 0.8))
    }
}

// MARK: - 底部标签栏（液态玻璃透镜：透明透镜罩住图标，长按凸起、滑动拉伸、边缘折射高光；
// 图标文字固定尺寸不缩放不拉伸不重叠，形变只发生在透镜层）
struct LiquidTabBar: View {
    @Binding var tab: Int
    var onSelect: (Int) -> Void
    private let items = [("连接", "tv"), ("应用", "square.grid.2x2.fill"), ("桌面", "house.fill"),
                         ("遥控", "appletvremote.gen4.fill"), ("更多", "ellipsis")]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragIndex: Int? = nil
    @State private var dragCenterX: CGFloat? = nil
    @State private var stretch: CGFloat = 1
    @State private var lastDragX: CGFloat? = nil
    @State private var lastDragTime: Date? = nil
    private let pad: CGFloat = 8
    private let barHeight: CGFloat = 78
    // 震动发生器复用，不在每次手势事件里新建
    private static let impact = UIImpactFeedbackGenerator(style: .medium)
    private static let selection = UISelectionFeedbackGenerator()
    private var pressing: Bool { dragCenterX != nil && !reduceMotion }

    var body: some View {
        GeometryReader { geo in
            let itemW = (geo.size.width - pad * 2) / CGFloat(items.count)
            let active = dragIndex ?? tab
            let restCenter = pad + itemW * (CGFloat(tab) + 0.5)
            let firstCenter = pad + itemW * 0.5
            let lastCenter = pad + itemW * (CGFloat(items.count) - 0.5)
            let lensCenter = dragCenterX.map { min(max($0, firstCenter), lastCenter) } ?? restCenter
            let lensW = (itemW - 2) * (pressing ? stretch : 1)
            let lensH = pressing ? (barHeight - 4) * 1.30 : barHeight - 12
            ZStack(alignment: .leading) {
                // 栏体
                Capsule()
                    .fill(.ultraThinMaterial)
                    .background(Color(red: 0.05, green: 0.06, blue: 0.12).opacity(0.55), in: Capsule())
                    .overlay(Capsule().stroke(
                        LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.10), .white.opacity(0.24)],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1.0))
                    .shadow(color: .black.opacity(0.42), radius: 20, y: 9)
                    .frame(width: geo.size.width, height: barHeight)
                // 图标文字层：固定尺寸，永不缩放/拉伸
                HStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                        VStack(spacing: 4) {
                            Image(systemName: item.1).font(.system(size: 26, weight: .semibold))
                            Text(item.0).font(.system(size: 13, weight: active == i ? .bold : .medium))
                        }
                        .foregroundStyle(active == i ? .white : .white.opacity(0.62))
                        .frame(width: itemW, height: barHeight)
                        .contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, pad)
                // 图标文字层不挂任何形变/shader：折射只靠透镜层边缘高光，
                // 避免选中图标文字被拉变形重叠（v3.4.4 实机问题，豆包版同结论）
                // 液态玻璃透镜层：罩在图标之上，长按凸起溢出栏高，滑动横向拉伸
                lens
                    .frame(width: lensW, height: lensH)
                    .offset(x: lensCenter - lensW / 2, y: pressing ? -7 : 0)
                    // 只在交互时绘制：拖动中透镜直接跟手（无弹簧追赶、无常驻动画），
                    // 松手才弹簧落位；常态零动画、零重绘。
                    .animation(pressing ? nil
                               : (reduceMotion ? .easeOut(duration: 0.15)
                                  : .spring(response: 0.34, dampingFraction: 0.72)), value: lensCenter)
                    .animation(reduceMotion ? .easeOut(duration: 0.15)
                               : .spring(response: 0.34, dampingFraction: 0.70), value: pressing)
                    .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: barHeight)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let idx = index(at: value.location.x, itemW: itemW)
                        if dragCenterX == nil {
                            Self.impact.prepare()
                            Self.impact.impactOccurred(intensity: 0.8)
                        } else if dragIndex != idx {
                            Self.selection.selectionChanged()
                        }
                        // 滑动速度 → 横向拉伸量（只拉透镜，不动图标）；
                        // 拉伸量量化、位移太小不写状态，减少手势中重绘次数
                        let now = Date()
                        if let lx = lastDragX, let lt = lastDragTime {
                            let dt = max(now.timeIntervalSince(lt), 0.001)
                            let v = abs(value.location.x - lx) / CGFloat(dt)
                            let target = reduceMotion ? 1 : min(1 + v / 3000, 1.32)
                            let quantized = (target * 50).rounded() / 50
                            if quantized != stretch { stretch = quantized }
                        }
                        lastDragX = value.location.x
                        lastDragTime = now
                        if dragCenterX == nil || abs(value.location.x - (dragCenterX ?? 0)) > 0.5 {
                            dragCenterX = value.location.x
                        }
                        if dragIndex != idx { dragIndex = idx }
                    }
                    .onEnded { value in
                        let idx = index(at: value.location.x, itemW: itemW)
                        dragCenterX = nil
                        dragIndex = nil
                        stretch = 1
                        lastDragX = nil
                        lastDragTime = nil
                        tab = idx
                        onSelect(idx)
                    }
            )
        }
        .frame(height: barHeight)
        .padding(.horizontal, 14).padding(.bottom, 12).padding(.top, 10)
    }

    /// 透明玻璃透镜：iOS 26 真 glassEffect 折射罩住图标；iOS 18 超薄材质+高光模拟。
    /// 边缘折射高光用角向渐变描边（青/白/粉细边），顶部一道镜面高光。
    @ViewBuilder
    private var lens: some View {
        ZStack {
            if #available(iOS 26.0, *) {
                Capsule().fill(Color.clear)
                    .glassEffect(.clear, in: Capsule())
            } else {
                Capsule().fill(.ultraThinMaterial)
                    .background(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.06), .white.opacity(0.14)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
            }
            // 顶部镜面高光
            Capsule()
                .fill(LinearGradient(colors: [.white.opacity(pressing ? 0.50 : 0.32), .white.opacity(0)],
                                     startPoint: .top, endPoint: .center))
                .padding(.horizontal, 8).padding(.top, 3).padding(.bottom, 20)
            // 边缘折射细边
            Capsule().stroke(
                AngularGradient(colors: [.white.opacity(0.85), .cyan.opacity(0.35), .white.opacity(0.12),
                                         .pink.opacity(0.35), .white.opacity(0.85)],
                                center: .center),
                lineWidth: pressing ? 1.7 : 1.1)
        }
        .shadow(color: .black.opacity(pressing ? 0.45 : 0.22), radius: pressing ? 22 : 10, y: pressing ? 11 : 4)
    }

    private func index(at x: CGFloat, itemW: CGFloat) -> Int {
        min(max(Int((x - pad) / itemW), 0), items.count - 1)
    }
}

