import SwiftUI

struct ReaderSettingsSheet: View {
    @ObservedObject var settings: ReadingSettingsStore
    @ObservedObject var player: AudioPlayerManager
    @Environment(\.dismiss) private var dismiss
    @State private var showParentGate = false

    private let adultRates: [Float] = [0.75, 0.85, 1.0, 1.25, 1.5, 1.75, 2.0]
    private let childRates: [Float] = [0.75, 0.85, 1.0, 1.25]

    private var displayedRates: [Float] {
        settings.isChildModeEnabled ? childRates : adultRates
    }

    private var childModeBinding: Binding<Bool> {
        Binding(
            get: { settings.isChildModeEnabled },
            set: { newValue in
                if newValue {
                    settings.enterChildMode(player: player)
                } else {
                    showParentGate = true
                }
            }
        )
    }

    var body: some View {
        AppNavigationView {
            Form {
                if ReadingSettingsStore.supportsChineseLearningFeatures {
                    Section {
                        Toggle("显示拼音（上拼音下汉字）", isOn: $settings.showPinyin)
                            .tint(BrandPalette.clownfishOrange)

                        Toggle("儿童模式（小学一年级）", isOn: childModeBinding)
                            .tint(BrandPalette.clownfishOrange)
                    } header: {
                        Text("认字与拼音")
                    } footer: {
                        Text("采用小学教学专用单层 a / g 拼音字体，按一年级课本标注「一 / 不」本调并智能判定多音字。开启儿童模式将自动放大字号、放慢语速并启用点字认字卡。")
                    }
                }

                Section("语速") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 10)], spacing: 10) {
                        ForEach(displayedRates, id: \.self) { rate in
                            let selected = abs(player.playbackRate - rate) < 0.01
                            Button {
                                player.playbackRate = rate
                            } label: {
                                Text(String(format: "%.2gx", rate))
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(
                                        selected ? BrandPalette.clownfishOrange : Color.secondary.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 10)
                                    )
                                    .foregroundStyle(selected ? .white : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                if !settings.isChildModeEnabled {
                    Section {
                        Toggle("锁屏与车机实时字幕", isOn: $settings.lockScreenLyricsEnabled)
                            .tint(BrandPalette.clownfishOrange)
                            .onValueChange(of: settings.lockScreenLyricsEnabled) { _ in
                                player.refreshNowPlayingInfo()
                            }
                    } header: {
                        Text("听读字幕")
                    } footer: {
                        Text("开启后，锁屏播放器、控制中心与蓝牙车机将实时滚动显示当前朗读内容。")
                    }
                }

                Section("睡眠定时") {
                    let options: [SleepTimerOption] = [.off, .minutes(15), .minutes(30), .minutes(45), .endOfChapter]
                    ForEach(options) { opt in
                        Button {
                            player.sleepTimer = opt
                        } label: {
                            HStack {
                                Text(opt.title)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if player.sleepTimer == opt {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(BrandPalette.clownfishOrange)
                                }
                            }
                        }
                    }
                }

                Section("阅读外观") {
                    HStack(spacing: 10) {
                        ForEach(ReaderTheme.allCases) { item in
                            let selected = settings.theme == item
                            Button {
                                settings.theme = item
                            } label: {
                                VStack(spacing: 6) {
                                    Group {
                                        if item == .system {
                                            HStack(spacing: 0) {
                                                ReaderTheme.paper.backgroundColor
                                                ReaderTheme.night.backgroundColor
                                            }
                                            .overlay {
                                                Image(systemName: "circle.lefthalf.filled")
                                                    .font(.headline)
                                                    .foregroundStyle(BrandPalette.clownfishOrange)
                                            }
                                        } else {
                                            item.backgroundColor
                                                .overlay {
                                                    Text("Aa")
                                                        .font(.headline)
                                                        .foregroundStyle(item.textColor)
                                                }
                                        }
                                    }
                                    .frame(height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .stroke(selected ? BrandPalette.clownfishOrange : Color.secondary.opacity(0.25), lineWidth: selected ? 2.5 : 1)
                                    )

                                    Text(item.displayName)
                                        .font(.caption.weight(selected ? .semibold : .regular))
                                        .foregroundStyle(selected ? BrandPalette.clownfishOrange : .primary)
                                }
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.vertical, 4)

                    if settings.isChildModeEnabled {
                        sliderSettingRow(title: String(localized: "儿童字号"), value: $settings.childFontSize, range: 22...36)
                    } else {
                        sliderSettingRow(title: String(localized: "字号"), value: $settings.fontSize, range: 15...26)
                    }

                    sliderSettingRow(title: String(localized: "行距"), value: $settings.lineSpacing, range: 6...22)
                }

                Section {
                    Picker("界面语言", selection: $settings.appLanguage) {
                        ForEach(AppLanguage.allCases) { lang in
                            if lang == .system {
                                Text(lang.displayName).tag(lang)
                            } else {
                                Text(verbatim: lang.displayName).tag(lang)
                            }
                        }
                    }

                    if settings.needsLanguageRestart {
                        Label("已切换语言，重新打开应用后完全生效。", systemImage: "arrow.clockwise.circle")
                            .font(.caption)
                            .foregroundStyle(BrandPalette.clownfishOrange)
                    }

                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("在系统设置中更改", systemImage: "gear")
                    }
                } header: {
                    Text("语言")
                } footer: {
                    Text("切换语言后，重新打开应用即可完全生效。")
                }
            }
            .navigationTitle("播放与阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showParentGate) {
                ParentGateSheet {
                    settings.exitChildMode(player: player)
                }
            }
        }
    }

    private func sliderSettingRow(title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue)) pt")
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: 1)
                .tint(BrandPalette.clownfishOrange)
        }
    }
}
