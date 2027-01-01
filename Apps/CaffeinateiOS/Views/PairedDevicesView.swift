import SwiftUI
import CaffeinateCore

/// Displays this iPhone's Ed25519 identity fingerprint and manages all paired Mac hosts.
struct PairedDevicesView: View {
    @Bindable var store: RemoteStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "This device’s Ed25519 fingerprint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(store.localFingerprint)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text(String(localized: "Device Identity"))
                } footer: {
                    Text(String(localized: "Keys stay in the Keychain on this device. Compare the fingerprint with the one in your Mac dashboard."))
                }

                Section(String(localized: "Trusted Macs")) {
                    if store.pairedPeers.isEmpty {
                        Text(String(localized: "No paired Macs"))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.pairedPeers) { peer in
                            NavigationLink {
                                ConnectionSettingsView(store: store, peer: peer)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(peer.name)
                                            .font(.body.weight(.medium))
                                        Spacer()
                                        if store.connectedPeer?.id == peer.id {
                                            Text(String(localized: "Connected"))
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(CaffeinateTheme.secureGreen)
                                        }
                                    }
                                    Text(String(localized: "Fingerprint: \(peer.fingerprint)"))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    if let host = peer.lastHost, let port = peer.lastPort {
                                        Text(String(localized: "Last address: \(host):\(String(port))"))
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.tertiary)
                                    }
                                    Label(String(localized: "Connection Settings"), systemImage: "network")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.tint)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(String(localized: "Unpair"), role: .destructive) {
                                    store.removePeer(peer)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(String(localized: "Keys and Paired Devices"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
    }
}
