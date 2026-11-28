import SwiftUI

/// Magpie's panel inside its Settings row: which accounts have a place in the
/// notch, whether addresses are drawn, and where the CLI is.
///
/// The checklist is the accounts the last `magpie accounts --json` listed, so
/// it is as long as the gateway's list (35 today) and sits in a scroll area.
/// Switching one off hides it from the rows *and* from the ring; the hidden
/// set is what is stored, so an account the CLI lists later shows up on its
/// own. Every change asks for a refresh, which re-filters the cached reading
/// without running the CLI again.
struct MagpieSettingsView: View {
    @ObservedObject var preferences: Preferences
    let refresh: () -> Void

    @State private var entries = MagpieAccountCatalog.shared.entries
    @State private var pathDraft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L10n.t("Accounts shown"))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.t("Show all")) {
                        preferences.magpieHiddenAccounts = []
                        refresh()
                    }
                    .disabled(preferences.magpieHiddenAccounts.isEmpty)
                    Button(L10n.t("Hide all")) {
                        preferences.magpieHiddenAccounts = Set(entries.map(\.id))
                        refresh()
                    }
                    .disabled(entries.isEmpty)
                }
                if entries.isEmpty {
                    Text(L10n.t("Accounts appear here after Magpie's first reading."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(entries) { entry in
                                Toggle(isOn: Binding(
                                    get: { preferences.isMagpieAccountShown(entry.id) },
                                    set: { shown in
                                        preferences.setMagpieAccount(entry.id, shown: shown)
                                        refresh()
                                    }
                                )) {
                                    Text(entry.title(showsUser: preferences.magpieShowsAccountUser))
                                        .lineLimit(1)
                                }
                                .toggleStyle(.checkbox)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 180)
                }
            }

            Toggle(L10n.t("Show account addresses"), isOn: $preferences.magpieShowsAccountUser)
                .toggleStyle(.checkbox)
                .onChange(of: preferences.magpieShowsAccountUser) { _ in refresh() }

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("magpie CLI path"))
                    .foregroundStyle(.secondary)
                TextField(L10n.t("Automatic (~/.local/bin, Homebrew, PATH)"), text: $pathDraft)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(maxWidth: 320)
                    .onSubmit {
                        preferences.magpieCLIPath = pathDraft
                        refresh()
                    }
                Text(L10n.t("Press Return to save. Leave empty to search automatically."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.top, 2)
        .onAppear {
            pathDraft = preferences.magpieCLIPath
            entries = MagpieAccountCatalog.shared.entries
        }
        .onReceive(NotificationCenter.default.publisher(for: MagpieAccountCatalog.didChange)) { _ in
            entries = MagpieAccountCatalog.shared.entries
        }
    }
}
