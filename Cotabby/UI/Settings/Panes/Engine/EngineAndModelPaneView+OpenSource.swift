import SwiftUI

/// In-process GGUF runtime, model discovery, downloads, and folder controls.
/// These members are internal because Swift extensions in separate files cannot share lexical `private` access;
/// the owning view itself remains module-internal.
extension EngineAndModelPaneView {
// MARK: - Open Source

    /// The selected model, which the fill-in-the-middle switch is for.
    private var fillInTheMiddleModel: String {
        runtimeModel.selectedModelFilename ?? runtimeModel.availableModels.first?.filename ?? ""
    }

    /// The fill-in-the-middle switch for the selected model: on unless the user turned it off for
    /// it, and always off for a model not trained for it.
    var fillInTheMiddleBinding: Binding<Bool> {
        let model = fillInTheMiddleModel
        return Binding(
            get: {
                RuntimeModelCatalog.isFillInTheMiddleTrained(model)
                    && !suggestionSettings.fillInTheMiddleOffModels.contains(model)
            },
            set: { isOn in
                var off = suggestionSettings.fillInTheMiddleOffModels.filter { $0 != model }
                if !isOn { off.append(model) }
                suggestionSettings.set(\.engine.fillInTheMiddleOffModels, off)
            }
        )
    }

    /// What the infill prompt is, and whether the selected model can use it.
    var fillInTheMiddleDescription: String {
        let what = "Writes the prompt as a message with a gap at the cursor, using the model's " +
            "fill-in-the-middle tokens, so text after the cursor is part of it. On by default for " +
            "models trained for it, set for each model."
        guard RuntimeModelCatalog.isFillInTheMiddleTrained(fillInTheMiddleModel) else {
            return what + " \(RuntimeModelCatalog.displayName(for: fillInTheMiddleModel)) is not trained " +
                "for fill-in-the-middle, so it uses the normal prompt."
        }
        return what
    }

    @ViewBuilder
    var openSourceSections: some View {
        Section("Runtime") {
            LabeledContent {
                Text(runtimeModel.state.summary)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            } label: {
                SettingsRowLabel(
                    title: "Model Status",
                    description: "Whether the local model is loaded and ready to generate. " +
                        "Loading takes a few seconds the first time.",
                    systemImage: "info.circle"
                )
            }
            .settingsItem(.modelStatus)
        }

        Section("Models") {
            Text("Download a model or add your own below. Models are stored locally on your Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if runtimeModel.availableModels.isEmpty {
                Text("No local GGUF models found. Download one below or add your own model file.")
                    .foregroundStyle(.secondary)
            } else {
                Picker(selection: selectedModelBinding) {
                    ForEach(runtimeModel.availableModels) { model in
                        Text(model.displayName).tag(model.filename)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Selected Model",
                        description: "Which downloaded model file generates suggestions. " +
                            "Larger models are slower but write better.",
                        systemImage: "shippingbox"
                    )
                }
                .settingsItem(.selectedModel)

                Toggle(isOn: fillInTheMiddleBinding) {
                    SettingsRowLabel(
                        title: "Fill-in-the-Middle Prompt",
                        description: fillInTheMiddleDescription,
                        systemImage: "text.insert"
                    )
                }
                .disabled(!RuntimeModelCatalog.isFillInTheMiddleTrained(fillInTheMiddleModel))
                .settingsItem(.fillInTheMiddle)
            }

            DownloadableModelCatalogView(
                modelDownloadManager: modelDownloadManager,
                onRefreshModels: refreshModels
            )
            .settingsItem(.downloadModels)

            HuggingFaceModelBrowserView(
                searchService: huggingFaceSearchService,
                modelDownloadManager: modelDownloadManager
            )
            .settingsItem(.huggingFaceBrowser)
        }

        Section("Folder") {
            LabeledContent {
                VStack(alignment: .trailing, spacing: 8) {
                    Text(modelDownloadManager.modelsDirectoryPath)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)

                    HStack(spacing: 8) {
                        Button("Open Folder") {
                            modelDownloadManager.openModelsDirectory()
                        }

                        Button("Refresh") {
                            refreshModels()
                        }
                    }
                }
            } label: {
                SettingsRowLabel(
                    title: "Models Folder",
                    description: "Where downloaded model files are stored on this Mac.",
                    systemImage: "folder"
                )
            }
            .settingsItem(.modelsFolder)

            Toggle(isOn: $lmStudioSourceEnabled) {
                SettingsRowLabel(
                    title: "Also Use LM Studio Models",
                    description: lmStudioModelsURL == nil
                        ? "Install LM Studio to load models from its library here."
                        : "Add models from your LM Studio library (~/.lmstudio/models) to the picker " +
                            "above. Downloads still save to Tako Tab's own folder.",
                    systemImage: "square.stack.3d.up"
                )
            }
            .disabled(lmStudioModelsURL == nil)
            .onChange(of: lmStudioSourceEnabled) { _, _ in
                modelDownloadManager.refreshSearchDirectories()
                refreshModels()
            }
            .settingsItem(.lmStudio)
        }

        if !runtimeModel.availableModels.isEmpty {
            Section("Installed") {
                ForEach(runtimeModel.availableModels) { model in
                    installedModelRow(model)
                }
            }
        }
    }
}
