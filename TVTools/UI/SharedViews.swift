import SwiftUI
import UIKit

struct LogCardView: View {
    @ObservedObject var store: LogStore
    @State private var followsBottom = true

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    SectionHeader(title: "日志")
                    Spacer()
                    if !followsBottom {
                        GhostButton(title: "回到底部", symbol: "arrow.down.to.line") {
                            followsBottom = true
                            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("logBottom", anchor: .bottom) }
                        }
                    }
                    if !store.text.isEmpty {
                        GhostButton(title: "清空", symbol: "trash") { store.clear() }
                    }
                }
                ScrollView {
                    Text(store.text.isEmpty ? "（暂无）" : store.text)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("logBottom")
                }
                .frame(maxHeight: 220)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 28
                } action: { _, atBottom in
                    followsBottom = atBottom
                }
                .onChange(of: store.text) { _, _ in
                    guard followsBottom else { return }
                    Task { @MainActor in
                        await Task.yield()
                        proxy.scrollTo("logBottom", anchor: .bottom)
                    }
                }
                .onAppear { proxy.scrollTo("logBottom", anchor: .bottom) }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading).glassPanel()
        }
    }
}

// MARK: - 赞赏页
struct AppreciationView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var saved = false

    var body: some View {
        ZStack {
            AuroraBackground()
            VStack(spacing: 20) {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                Spacer()
                Image(systemName: "heart.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(LinearGradient(colors: [.pink, .orange],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                Text("谢谢你的支持")
                    .font(.system(size: 26, weight: .bold)).tracking(-0.4).foregroundStyle(.white)
                Text("这个工具是免费做的，帮到你的话\n扫码请作者喝杯咖啡，金额随意。")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                Image("Appreciation")
                    .resizable().scaledToFit()
                    .frame(maxWidth: 320)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(.white.opacity(0.18), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
                Text("微信扫一扫赞赏")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
                Button {
                    if let img = UIImage(named: "Appreciation") {
                        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                        saved = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                } label: {
                    Label(saved ? "已保存到相册" : "保存赞赏码到相册",
                          systemImage: saved ? "checkmark.circle.fill" : "square.and.arrow.down")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 26).padding(.vertical, 14)
                        .background(LinearGradient(colors: [.pink, .orange],
                                                   startPoint: .leading, endPoint: .trailing),
                                    in: Capsule())
                        .shadow(color: .pink.opacity(0.45), radius: 14, y: 6)
                }
                .buttonStyle(LiquidPress())
                Spacer()
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
        .preferredColorScheme(.dark)
    }
}

/// 开机启动弧线展开：一条光弧画出圆环、图标浮现后淡出，约 1.1 秒，点按可跳过。
struct LaunchArcView: View {
    let reduceMotion: Bool
    var onDone: () -> Void
    @State private var trim: CGFloat = 0
    @State private var shown = false
    var body: some View {
        ZStack {
            AuroraBackground()
            VStack(spacing: 18) {
                ZStack {
                    Circle().stroke(.white.opacity(0.10), lineWidth: 3).frame(width: 132, height: 132)
                    Circle()
                        .trim(from: 0, to: trim)
                        .stroke(LinearGradient(colors: [.cyan, .blue, .purple],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .frame(width: 132, height: 132)
                        .rotationEffect(.degrees(-90))
                        .shadow(color: .blue.opacity(0.6), radius: 10)
                    Image(systemName: "tv.fill")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundStyle(.white)
                        .scaleEffect(shown ? 1 : 0.7).opacity(shown ? 1 : 0)
                }
                Text("TV 桌面工具").font(.system(size: 22, weight: .bold)).foregroundStyle(.white)
                    .opacity(shown ? 1 : 0).offset(y: shown ? 0 : 8)
                Text("开发者：贤哲").font(.caption).foregroundStyle(.white.opacity(0.55))
                    .opacity(shown ? 1 : 0)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onDone() }
        .onAppear {
            if reduceMotion {
                shown = true; trim = 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { onDone() }
            } else {
                withAnimation(.easeOut(duration: 0.72)) { trim = 1 }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82).delay(0.20)) { shown = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
                    withAnimation(.easeOut(duration: 0.3)) { onDone() }
                }
            }
        }
    }
}

struct BreathingDot: View {
    let on: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            Circle().fill(on ? Color.green.opacity(0.18) : Color.clear)
                .frame(width: 18, height: 18)
            Circle().fill(on ? Color.green : Color.white.opacity(0.3))
                .frame(width: 9, height: 9)
                .shadow(color: on ? .green.opacity(0.55) : .clear, radius: 3)
        }
        .frame(width: 18, height: 18)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: on)
    }
}

struct RadarView: View {
    @State private var sweep = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            // 静态圈用 Canvas 一次画完，不参与每帧重绘
            Canvas { ctx, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                for i in 1...3 {
                    let r = CGFloat(i) * 26
                    let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                    ctx.stroke(Path(ellipseIn: rect),
                               with: .color(.cyan.opacity(0.35 - Double(i) * 0.08)), lineWidth: 1)
                }
                let dot = CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)
                ctx.fill(Path(ellipseIn: dot), with: .color(.cyan))
            }
            // 扫掠只做旋转变换（GPU 合成），无阴影无模糊，不抢主线程
            Capsule().fill(LinearGradient(colors: [.cyan.opacity(0.65), .clear], startPoint: .leading, endPoint: .trailing))
                .frame(width: 78, height: 3)
                .offset(x: 39)
                .rotationEffect(.degrees(sweep ? 360 : 0))
        }
        .frame(height: 170)
        .frame(maxWidth: .infinity)
        .onAppear { if !reduceMotion { withAnimation(.linear(duration: 3.0).repeatForever(autoreverses: false)) { sweep = true } } }
    }
}
