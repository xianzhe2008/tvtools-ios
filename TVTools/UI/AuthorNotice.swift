import SwiftUI

struct AuthorNotice: View {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "4.4.3"
    static let source = URL(string: "https://github.com/xianzhe2008/tvtools-ios")!
    let acknowledge: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        IconBadge(symbol: "checkmark.shield.fill", colors: [.mint, .teal], size: 48)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("TV 桌面工具").font(.headline)
                            Text("贤哲出品 · v\(Self.version)").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Text("永久免费，谨防倒卖")
                        .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text("本软件免费提供，无需购买激活码或付费解锁功能。赞赏完全自愿，不影响使用。")
                        .font(.body).lineSpacing(4)
                    Text("如果有人向你收取软件费用，请保留交易记录，向交易平台申请退款或举报。")
                        .font(.subheadline).foregroundStyle(.orange).lineSpacing(3)
                    Divider()
                    Text("© 2026 贤哲").font(.subheadline.bold())
                    Text("本软件的原创代码、界面设计及文案归贤哲所有。未经授权，禁止倒卖、捆绑收费或冒用作者名义发布。第三方应用和开源组件的权利归各自权利人，适用其原有许可。")
                        .font(.footnote).foregroundStyle(.secondary).lineSpacing(3)
                    Link(destination: Self.source) {
                        Label("到 GitHub 核对官方项目", systemImage: "arrow.up.right.square")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.mint)
                    }.frame(minHeight: 44)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
            }
            Button(action: acknowledge) {
                Text("我知道了").font(.headline).foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Color.mint, in: Capsule())
            }.buttonStyle(LiquidPress(cornerRadius: 26)).padding(.horizontal, 22).padding(.vertical, 12)
        }
        .background(AuroraBackground())
        .preferredColorScheme(.dark)
        .presentationDetents([.fraction(0.82), .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled()
    }
}
