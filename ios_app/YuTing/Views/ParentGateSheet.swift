import SwiftUI

/// 家长防误触验证弹窗：随机生成乘法口算题，连续答错 3 次自动冷却 3 秒防连点蒙猜。
struct ParentGateSheet: View {
    let onVerified: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var factorA: Int = 7
    @State private var factorB: Int = 8
    @State private var options: [Int] = [48, 54, 56, 63]
    @State private var errorHint: String?
    @State private var wrongAttempts: Int = 0
    @State private var isCoolingDown: Bool = false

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
                            handleSelection(val)
                        } label: {
                            Text("\(val)")
                                .font(.title2.weight(.bold).monospacedDigit())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                                .background(
                                    BrandPalette.oceanTeal.opacity(isCoolingDown ? 0.06 : 0.12),
                                    in: RoundedRectangle(cornerRadius: 14)
                                )
                                .foregroundStyle(isCoolingDown ? .secondary : BrandPalette.oceanTeal)
                        }
                        .buttonStyle(.plain)
                        .disabled(isCoolingDown)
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

    private func handleSelection(_ val: Int) {
        guard !isCoolingDown else { return }
        if val == factorA * factorB {
            dismiss()
            DispatchQueue.main.async {
                onVerified()
            }
            return
        }

        wrongAttempts += 1
        if wrongAttempts >= 3 {
            wrongAttempts = 0
            isCoolingDown = true
            errorHint = String(localized: "连续答错次数过多，请稍候 3 秒再试")
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await MainActor.run {
                    isCoolingDown = false
                    errorHint = nil
                    regenerateQuestion()
                }
            }
        } else {
            errorHint = String(localized: "答案不对哦，请再试一题")
            regenerateQuestion()
        }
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
