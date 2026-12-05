import AppKit
import SwiftUI

struct ModelSettingsView: View {
    @ObservedObject var store: AppStore

    var body: some View {
        Form {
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
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("内置音色模型 (CustomVoice)")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Menu("常用预设") {
                            ForEach(PipelineConfig.presetCustomVoiceModels, id: \.self) { model in
                                Button(model) {
                                    store.config.customVoiceModelId = model
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                    TextField("mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16", text: $store.config.customVoiceModelId)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("声音克隆模型 (VoiceClone Base)")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Menu("常用预设") {
                            ForEach(PipelineConfig.presetVoiceCloneModels, id: \.self) { model in
                                Button(model) {
                                    store.config.voiceCloneModelId = model
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                    TextField("mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit", text: $store.config.voiceCloneModelId)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                }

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
                LabeledContent("章节合成", value: "优先查找作者原声")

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
                HStack {
                    Text("Temperature")
                        .frame(width: 140, alignment: .leading)
                    Slider(value: $store.config.temperature, in: 0.1...1.2, step: 0.05)
                    Text(String(format: "%.2f", store.config.temperature))
                        .font(.system(.callout, design: .monospaced))
                        .frame(width: 48, alignment: .trailing)
                }

                HStack {
                    Text("Top-P")
                        .frame(width: 140, alignment: .leading)
                    Slider(value: $store.config.topP, in: 0.5...1.0, step: 0.05)
                    Text(String(format: "%.2f", store.config.topP))
                        .font(.system(.callout, design: .monospaced))
                        .frame(width: 48, alignment: .trailing)
                }

                HStack {
                    Text("Repetition Penalty")
                        .frame(width: 140, alignment: .leading)
                    Slider(value: $store.config.repetitionPenalty, in: 1.0...1.5, step: 0.05)
                    Text(String(format: "%.2f", store.config.repetitionPenalty))
                        .font(.system(.callout, design: .monospaced))
                        .frame(width: 48, alignment: .trailing)
                }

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
                        pickDirectory { store.config.pipelineDir = $0 }
                    }
                }

                HStack {
                    TextField("uv 可执行文件路径", text: $store.config.uvPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                    Button("选择...") {
                        pickFile { store.config.uvPath = $0 }
                    }
                }

                HStack(spacing: 14) {
                    envBadge("管线目录", ok: store.environmentStatus.pipelineDirExists)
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
                        let port = store.config.port
                        let dir = store.config.audiobooksDir
                        var reset = PipelineConfig.default
                        reset.port = port
                        reset.audiobooksDir = dir
                        store.config = reset
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("模型与配置")
    }

    private func envBadge(_ name: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(ok ? .green : .red)
                .font(.caption)
            Text(name)
                .font(.caption)
        }
    }

    private func pickDirectory(onPick: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            onPick(url.path)
        }
    }

    private func pickFile(onPick: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            onPick(url.path)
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
