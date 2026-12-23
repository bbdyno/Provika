//
//  SettingsView.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import SwiftUI

struct SettingsView: View {
    @State private var viewModel = SettingsViewModel()
    @State private var showPublicKey = false

    var body: some View {
        NavigationStack {
            Form {
                // 녹화
                Section(ProvikaStrings.Localizable.Settings.Section.recording) {
                    Picker(ProvikaStrings.Localizable.Settings.quality, selection: $viewModel.videoQuality) {
                        ForEach(SettingsViewModel.VideoQuality.allCases, id: \.self) { quality in
                            Text(quality.rawValue).tag(quality)
                        }
                    }

                    Picker(ProvikaStrings.Localizable.Settings.codec, selection: $viewModel.codec) {
                        ForEach(SettingsViewModel.VideoCodec.allCases, id: \.self) { codec in
                            Text(codec.rawValue).tag(codec)
                        }
                    }

                    Picker(ProvikaStrings.Localizable.Settings.preRecord, selection: $viewModel.preRecordDuration) {
                        ForEach(SettingsViewModel.PreRecordDuration.allCases, id: \.self) { duration in
                            Text(duration.displayName).tag(duration)
                        }
                    }

                    Toggle(ProvikaStrings.Localizable.Settings.detailBoost, isOn: $viewModel.detailBoost)
                }

                // 스마트 블랙박스 & 자동 감지
                Section(ProvikaStrings.Localizable.Settings.Section.sentinel) {
                    Toggle(ProvikaStrings.Localizable.Settings.keepScreenOn, isOn: $viewModel.keepScreenOn)
                    Toggle(ProvikaStrings.Localizable.Settings.oledDimming, isOn: $viewModel.oledDimming)
                    Toggle(ProvikaStrings.Localizable.Settings.autoPlateDetection, isOn: $viewModel.autoPlateDetection)
                    Toggle(ProvikaStrings.Localizable.Settings.autoViolationRecording, isOn: $viewModel.autoViolationRecording)

                    Picker(ProvikaStrings.Localizable.Settings.impactSensitivity, selection: $viewModel.impactSensitivity) {
                        ForEach(SettingsViewModel.ImpactSensitivity.allCases, id: \.self) { sensitivity in
                            Text(sensitivity.displayName).tag(sensitivity)
                        }
                    }
                }

                // 빠른 촬영
                Section {
                    Picker(ProvikaStrings.Localizable.Settings.QuickLaunch.title, selection: $viewModel.quickLaunchAction) {
                        ForEach(QuickLaunchAction.allCases, id: \.self) { action in
                            Text(action.displayName).tag(action)
                        }
                    }

                    NavigationLink {
                        QuickCaptureGuideView()
                    } label: {
                        Label(ProvikaStrings.Localizable.Settings.QuickCapture.Guide.title, systemImage: "bolt.fill")
                    }
                } header: {
                    Text(ProvikaStrings.Localizable.Settings.Section.quickCapture)
                } footer: {
                    Text(ProvikaStrings.Localizable.Settings.QuickLaunch.footer)
                }

                // 저장소
                Section(ProvikaStrings.Localizable.Settings.Section.storage) {
                    HStack {
                        Text(ProvikaStrings.Localizable.Settings.storageUsed)
                        Spacer()
                        Text(verbatim: viewModel.formattedStorageUsed)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(ProvikaStrings.Localizable.Settings.storageUsed)
                    .accessibilityValue(viewModel.formattedStorageUsed)

                    Picker(ProvikaStrings.Localizable.Settings.autoDelete, selection: $viewModel.autoDeletePolicy) {
                        ForEach(SettingsViewModel.AutoDeletePolicy.allCases, id: \.self) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                }

                // 오버레이
                Section(ProvikaStrings.Localizable.Settings.Section.overlay) {
                    Toggle(ProvikaStrings.Localizable.Settings.Overlay.timestamp, isOn: $viewModel.showTimestamp)
                    Toggle(ProvikaStrings.Localizable.Settings.Overlay.location, isOn: $viewModel.showLocation)
                    Toggle(ProvikaStrings.Localizable.Settings.Overlay.device, isOn: $viewModel.showDeviceInfo)
                }

                // 보안
                Section(ProvikaStrings.Localizable.Settings.Section.security) {
                    Button(ProvikaStrings.Localizable.Settings.PublicKey.show) {
                        viewModel.loadPublicKey()
                        showPublicKey = true
                    }

                    Button(ProvikaStrings.Localizable.Settings.SigningKey.regenerate, role: .destructive) {
                        viewModel.showRegenerateKeyAlert = true
                    }
                }

                // 개발자 후원
                Section {
                    NavigationLink {
                        SupportDeveloperView()
                    } label: {
                        Label(ProvikaStrings.Localizable.Support.title, systemImage: "heart.fill")
                            .foregroundStyle(.red)
                    }
                }

                // 정보
                Section(ProvikaStrings.Localizable.Settings.Section.about) {
                    HStack {
                        Text(ProvikaStrings.Localizable.Settings.version)
                        Spacer()
                        Text(viewModel.appVersion)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(ProvikaStrings.Localizable.Settings.title)
            .onAppear {
                viewModel.refreshStorageUsed()
            }
            .sheet(isPresented: $showPublicKey) {
                publicKeySheet
            }
            .alert(ProvikaStrings.Localizable.Settings.SigningKey.Confirm.title, isPresented: $viewModel.showRegenerateKeyAlert) {
                Button(ProvikaStrings.Localizable.Common.cancel, role: .cancel) {}
                Button(ProvikaStrings.Localizable.Settings.SigningKey.Confirm.action, role: .destructive) {
                    viewModel.regenerateKey()
                }
            } message: {
                Text(ProvikaStrings.Localizable.Settings.SigningKey.Confirm.message)
            }
        }
    }

    private var publicKeySheet: some View {
        NavigationStack {
            ScrollView {
                Text(viewModel.publicKeyPEM)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding()
            }
            .navigationTitle(ProvikaStrings.Localizable.Settings.PublicKey.show)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ProvikaStrings.Localizable.Common.ok) {
                        showPublicKey = false
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        UIPasteboard.general.string = viewModel.publicKeyPEM
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .accessibilityLabel(ProvikaStrings.Localizable.Settings.PublicKey.copy)
                    .accessibilityHint(ProvikaStrings.Localizable.Settings.PublicKey.copy)
                    .accessibilityIdentifier("copyPublicKeyButton")
                }
            }
        }
    }
}
