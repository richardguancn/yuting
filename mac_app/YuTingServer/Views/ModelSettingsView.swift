import SwiftUI

struct ModelSettingsView: View {
    @ObservedObject var store: AppStore

    var body: some View {
        Form {
            Section("应用语言") {
                Picker("界面语言", selection: $store.appLanguage) {
                    ForEach(AppLanguage.allCases) { lang in
                        if lang == .system {
                            Text(lang.displayName).tag(lang)
                        } else {
                            Text(verbatim: lang.displayName).tag(lang)
                        }
                    }
                }

                if store.needsLanguageRestart {
                    HStack(spacing: 10) {
                        Label("重新启动应用后所有界面将完全生效。", systemImage: "arrow.clockwise.circle")
                            .font(.caption)
                            .foregroundStyle(BrandPalette.clownfishOrange)
                        Spacer()
                        Button("立即重启") {
                            store.relaunchApp()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BrandPalette.clownfishOrange)
                        .controlSize(.small)
                    }
                }
            }

            Section("合成模型") {
                Picker("默认模型", selection: $store.config.ttsEngine) {
                    ForEach(TTSEngine.allCases) { engine in
                        Text(engine.label).tag(engine)
                    }
                }

                if store.config.ttsEngine == .cosyVoice3RL {
                    Text("有作者原声时使用 CosyVoice 3 RL。找不到原声时，用 Qwen 合成指定的备用音色。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Qwen 模型配置") {
                modelField(
                    title: String(localized: "内置音色模型 (CustomVoice)"),
                    placeholder: "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16",
                    presets: PipelineConfig.presetCustomVoiceModels,
                    value: $store.config.customVoiceModelId
                )

                modelField(
                    title: String(localized: "声音克隆模型 (VoiceClone Base)"),
                    placeholder: "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit",
                    presets: PipelineConfig.presetVoiceCloneModels,
                    value: $store.config.voiceCloneModelId
                )

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("本机已缓存模型 (~/.cache/huggingface/hub)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("刷新缓存列表") {
                            store.refreshCachedModels()
                        }
                        .buttonStyle(.link)
                        .controlSize(.small)
                    }

                    if store.cachedModels.isEmpty {
                        Text("未扫描到本地 HuggingFace 缓存模型，首次合成时将自动下载。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.cachedModels, id: \.self) { model in
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.seal.fill")
                                    .foregroundStyle(.green)
                                    .font(.caption)
                                Text(model)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                Spacer()
                                Button("设为内置模型") {
                                    store.config.customVoiceModelId = model
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                Button("设为克隆模型") {
                                    store.config.voiceCloneModelId = model
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                }
            }

            Section("中文配音") {
                LabeledContent("章节合成", value: String(localized: "优先查找作者原声"))

                Picker("默认备用音色", selection: $store.config.defaultSpeaker) {
                    PresetSpeakerOptions()
                    if PipelineConfig.presetSpeakerLabel(store.config.defaultSpeaker) == nil {
                        Text(store.config.defaultSpeaker).tag(store.config.defaultSpeaker)
                    }
                }

                Picker("克隆策略", selection: $store.config.cloneStrategy) {
                    Text("自动（跨语种走纯声纹 x-vector，同语种有文本走 ICL）").tag("auto")
                    Text("纯声纹提取 (xvector)").tag("xvector")
                    Text("上下文克隆 (icl，需同语种参考文本)").tag("icl")
                }

                Picker("试听语种", selection: $store.config.targetLanguage) {
                    ForEach(PipelineConfig.presetTargetLanguages, id: \.id) { item in
                        Text(item.label).tag(item.id)
                    }
                }
            }

            Section("Qwen 推理与并行设置") {
                parameterSlider("Temperature", value: $store.config.temperature, range: 0.1...1.2)
                parameterSlider("Top-P", value: $store.config.topP, range: 0.5...1.0)
                parameterSlider("Repetition Penalty", value: $store.config.repetitionPenalty, range: 1.0...1.5)

                Stepper(value: $store.config.batchSize, in: 1...8) {
                    HStack {
                        Text("并发批大小 (Batch Size)")
                            .frame(width: 155, alignment: .leading)
                        Text("\(store.config.batchSize) 句并发")
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(BrandPalette.clownfishOrange)
                    }
                }

                Text("Qwen 使用此设置。CosyVoice 3 RL 会复用作者音色，逐句合成。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("导读生成配置（作者简介与写作背景 / 全书概览）") {
                Toggle("导入 EPUB 时默认自动生成导读", isOn: $store.config.autoGenerateIntroOnImport)

                TextField("OpenAI 兼容 Base URL（可选，如 https://api.deepseek.com/v1）", text: $store.config.llmBaseURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))

                TextField("模型名称（可选，如 deepseek-chat / gpt-4o-mini / qwen2.5）", text: $store.config.llmModel)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))

                SecureField("API Key（本地模型如 Ollama 可留空）", text: $store.config.llmAPIKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))

                Text("留空亦可开箱使用：将自动检索维基百科权威摘要并结合随书作者简介、前言写作背景与各章导语汇编；配置任意 OpenAI 兼容模型可进一步润色为播客级口语导读。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("管线运行环境与路径") {
                HStack {
                    TextField("audiobook_pipeline 目录", text: $store.config.pipelineDir)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                    Button("选择...") {
                        if let url = FilePanelHelper.pick(chooseDirectories: true, chooseFiles: false) {
                            store.config.pipelineDir = url.path
                        }
                    }
                }

                HStack {
                    TextField("uv 可执行文件路径", text: $store.config.uvPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                    Button("选择...") {
                        if let url = FilePanelHelper.pick(chooseDirectories: false, chooseFiles: true) {
                            store.config.uvPath = url.path
                        }
                    }
                }

                HStack(spacing: 14) {
                    envBadge(String(localized: "管线目录"), ok: store.environmentStatus.pipelineDirExists)
                    envBadge(".venv/audiobook", ok: store.environmentStatus.venvAudiobookExists)
                    envBadge("uv", ok: store.environmentStatus.uvExists)
                    envBadge("ffmpeg", ok: store.environmentStatus.ffmpegExists)
                    envBadge("ffprobe", ok: store.environmentStatus.ffprobeExists)
                    Spacer()
                    Button("重新检测") {
                        store.updateEnvironmentStatus()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("恢复默认模型与参数") {
                        // 仅重置模型与生成参数，保留服务、LLM API Key 与环境路径配置
                        let current = store.config
                        var reset = PipelineConfig.default
                        reset.port = current.port
                        reset.autoStartServer = current.autoStartServer
                        reset.audiobooksDir = current.audiobooksDir
                        reset.pipelineDir = current.pipelineDir
                        reset.uvPath = current.uvPath
                        reset.llmBaseURL = current.llmBaseURL
                        reset.llmAPIKey = current.llmAPIKey
                        reset.llmModel = current.llmModel
                        reset.autoGenerateIntroOnImport = current.autoGenerateIntroOnImport
                        store.config = reset
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("模型与配置")
    }

    private func modelField(
        title: String,
        placeholder: String,
        presets: [String],
        value: Binding<String>
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Menu("常用预设") {
                    ForEach(presets, id: \.self) { model in
                        Button(model) { value.wrappedValue = model }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            TextField(placeholder, text: value)
                .textFieldStyle(.roundedBorder)
                .font(.system(.callout, design: .monospaced))
        }
    }

    private func parameterSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 140, alignment: .leading)
            Slider(value: value, in: range, step: 0.05)
            Text(String(format: "%.2f", value.wrappedValue))
                .font(.system(.callout, design: .monospaced))
                .frame(width: 48, alignment: .trailing)
        }
    }

    private func envBadge(_ name: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(ok ? .green : .red)
                .font(.caption)
            Text(name).font(.caption)
        }
    }
}

struct PresetSpeakerOptions: View {
    var body: some View {
        ForEach(PipelineConfig.presetSpeakerGroups, id: \.title) { group in
            Section(group.title) {
                ForEach(group.speakers, id: \.id) { speaker in
                    Text(speaker.label).tag(speaker.id)
                }
            }
        }
    }
}
