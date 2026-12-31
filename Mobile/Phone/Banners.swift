import MixerRemote
import SwiftUI

struct StoppedBar: View {
    @Environment(\.perform) private var perform

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Stopped").font(.headline)
                Text("Added apps play at their own volume.").font(.footnote).foregroundStyle(Palette.subdued)
            }
            Spacer(minLength: 0)
            PrimaryButton("Start mixing") { perform(.setMixing(true)) }
        }
        .padding(14)
        .background(Palette.warning.opacity(0.13), in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 14).padding(.bottom, 10)
    }
}

/// The most important notice, and how many more there are.
struct NoticeBar: View {
    let notice: RemoteNotice
    let others: Int
    @Environment(\.showSheet) private var showSheet

    var body: some View {
        HStack(spacing: 10) {
            NoticeText(notice: notice)
            Spacer(minLength: 0)
            NoticeActions(notice: notice)
            if others > 0 {
                Button("+\(others)") { showSheet(.notices) }
                    .buttonStyle(.bordered).tint(.primary)
                    .accessibilityLabel(others == 1 ? "1 more notice" : "\(others) more notices")
            }
        }
        .font(.footnote)
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
        .background(notice.color.opacity(0.13), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 14).padding(.bottom, 10)
    }
}

extension RemoteNotice {
    var color: Color {
        isWarning ? Palette.warning : Palette.teal
    }
}

struct NoticeText: View {
    let notice: RemoteNotice

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: notice.isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(notice.color)
            Text(notice.text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct NoticeActions: View {
    let notice: RemoteNotice
    @Environment(\.perform) private var perform

    var body: some View {
        ForEach(notice.actions, id: \.self) { action in
            Button(action) { perform(.answer(notice: notice.id, action: action)) }
                .buttonStyle(.bordered).tint(notice.color).fontWeight(.semibold)
        }
    }
}
