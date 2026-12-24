import SwiftUI

struct AboutSection: View {
    @State private var showsLicenses = false
    #if os(macOS)
    @State private var showsAboutMe = false
    @ObservedObject private var updater = Updater.shared
    #endif

    var body: some View {
        Group {
            Section("About") {
                LabeledContent(
                    "Version",
                    value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.6"
                )
                Text("An unofficial client built on the public YouTube Data API v3. Not affiliated with YouTube or Google.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Open Source Licenses") { showsLicenses = true }
                Link("Privacy Policy", destination: URL(string: "https://atomtoto.github.io/Better-YouTube/privacy.html")!)
                #if os(macOS)
                LabeledContent {
                    Button("About Me…") { showsAboutMe = true }
                } label: {
                    Label("The person behind it", systemImage: "person.crop.circle")
                }
                #else
                NavigationLink {
                    AboutMeView()
                } label: {
                    Label("About Me", systemImage: "person.crop.circle")
                }
                #endif
            }
            #if os(macOS)
            // Only the Mac updates itself: the App Store does it on an iPhone, iPad and Watch,
            // so there is nothing to offer there.
            Section("Updates") {
                Toggle(
                    "Automatically check for updates",
                    isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: { updater.automaticallyChecksForUpdates = $0 }
                    )
                )
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
                Text("New versions come from the project's GitHub releases.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            #endif
        }
        #if os(macOS)
        .sheet(isPresented: $showsAboutMe) {
            NavigationStack {
                AboutMeView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showsAboutMe = false }
                        }
                    }
            }
            .frame(minWidth: 440, idealWidth: 520, minHeight: 480, idealHeight: 560)
        }
        #endif
        .sheet(isPresented: $showsLicenses) {
            NavigationStack {
                ScrollView {
                    Text(Self.licenses)
                        .font(.footnote)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle("Open Source Licenses")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showsLicenses = false }
                    }
                }
            }
            .frame(minWidth: 300, minHeight: 400)
        }
    }

    private static let licenses: String = {
        guard let url = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return String(localized: "License notices are unavailable.") }
        return text
    }()
}
