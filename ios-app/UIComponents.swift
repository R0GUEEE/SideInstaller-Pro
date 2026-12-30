import SwiftUI

/// Shared building blocks for the refreshed SideInstaller screens: section
/// eyebrows, status chips, copyable values, empty states and transfer progress.
/// Each one sits on the existing `AppBackground` / `PanelCard` language.

struct SectionLabel: View {
    let title: String
    var icon: String? = nil
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 7) {
            if let icon {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
            }
            Text(title.uppercased())
                .font(.caption2.weight(.bold))
                .tracking(0.7)
        }
        .foregroundStyle(tint)
    }
}

/// A tappable status chip used by the Install readiness strip and toolbar.
struct DashboardPill: View {
    let text: String
    let icon: String
    var tint: Color = Theme.accent2
    var action: (() -> Void)? = nil

    var body: some View {
        let content = HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2.weight(.bold))
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(tint.opacity(0.14)))
        .overlay(Capsule().strokeBorder(tint.opacity(0.22), lineWidth: 0.7))
        .fixedSize(horizontal: true, vertical: false)
        if let action {
            Button(action: action) { content }.buttonStyle(.plain)
        } else {
            content
        }
    }
}

/// Left-aligned label, monospaced value, optional one-tap copy.
struct KeyValueRow: View {
    let label: String
    let value: String
    var copyable: Bool = false
    var tint: Color = .primary
    @State private var copied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 100, alignment: .leading)
            Text(value)
                .font(.caption.monospaced())
                .foregroundStyle(tint)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if copyable {
                Button {
                    UIPasteboard.general.string = value
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(copied ? .green : .secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(L("Copy %@", label))
            }
        }
    }
}

/// A calm placeholder for an empty list or an unloaded measurement.
struct EmptyStateCard: View {
    let icon: String
    let title: String
    var message: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(Theme.accent2.opacity(0.8))
            Text(title)
                .font(.subheadline.weight(.semibold))
            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle).font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }
}

/// Honest progress for a streaming backup or restore: there is no total file
/// count until the walk finishes, so the bar is indeterminate and the byte
/// count and current path give the real detail.
struct TransferProgressCard: View {
    let progress: ContainerTransferProgress
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("%d file(s) · %@", progress.filesDone,
                       ByteCountFormatter.string(fromByteCount: progress.bytesDone, countStyle: .file)))
                    .font(.caption.monospacedDigit())
                Spacer()
                Button(L("Cancel"), role: .cancel, action: cancel)
                    .font(.caption)
            }
            if !progress.currentPath.isEmpty {
                Text(progress.currentPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Theme.accent.opacity(0.10)))
    }
}

/// A metric tile for diagnostics and container summaries.
struct StatTile: View {
    let icon: String
    let value: String
    let label: String
    var tint: Color = Theme.accent2

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.caption2.weight(.bold))
                Text(label.uppercased()).font(.caption2.weight(.semibold))
            }
            .foregroundStyle(tint)
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(.white.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(.white.opacity(0.08), lineWidth: 0.8))
    }
}
