import SwiftUI

/// 家长防误触验证弹窗：随机生成乘法口算题，防止一年级小朋友误退出儿童模式。
struct ParentGateSheet: View {
    let onVerified: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var factorA: Int = 7
    @State private var factorB: Int = 8
    @State private var options: [Int] = [48, 54, 56, 63]
    @State private var errorHint: String?

    var body: some View {
        AppNavigationView {
            VStack(spacing: 22) {
                VStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(BrandPalette.oceanTeal)

                    Text("家长验证")
                        .font(.title2.weight(.bold))

                    Text("请家长算出下方乘法题，确认退出儿童模式")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 8)

                Text("\(factorA) × \(factorB) = ?")
                    .font(.system(size: 38, weight: .bold, design: .rounded).monospacedDigit())
                    .padding(.vertical, 16)
                    .padding(.horizontal, 28)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(options, id: \.self) { val in
                        Button {
                            if val == factorA * factorB {
                                dismiss()
                                onVerified()
                            } else {
                                errorHint = "答案不对哦，请再试一题"
                                regenerateQuestion()
                            }
                        } label: {
                            Text("\(val)")
                                .font(.title2.weight(.bold).monospacedDigit())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                                .background(BrandPalette.oceanTeal.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                                .foregroundStyle(BrandPalette.oceanTeal)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)

                if let errorHint {
                    Text(errorHint)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red)
                }

                Spacer()
            }
            .padding(20)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                regenerateQuestion()
            }
        }
        .appSheetHeight(allowsLarge: false)
    }

    private func regenerateQuestion() {
        let a = Int.random(in: 6...9)
        let b = Int.random(in: 6...9)
        let answer = a * b
        var set: Set<Int> = [answer]
        let deltas = [-9, -8, -7, -6, -4, -3, 3, 4, 6, 7, 8, 9]
        while set.count < 4 {
            let cand = answer + (deltas.randomElement() ?? 4)
            if cand > 10 && cand != answer {
                set.insert(cand)
            }
        }
        factorA = a
        factorB = b
        options = Array(set).shuffled()
    }
}
