import SwiftUI
import PromptistryKit

struct PaletteView: View {
    @ObservedObject var state: AppState
    var onCopy: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search prompts…", text: $state.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .onSubmit { onCopy() }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)

            if !state.toolCounts.isEmpty {
                HStack(spacing: 6) {
                    filterChip(nil, label: "All")
                    ForEach(state.toolCounts, id: \.tool) { t in
                        filterChip(t.tool, label: "\(t.tool) \(t.count)")
                    }
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.bottom, 8)
            }

            Divider()

            if !state.statusText.isEmpty {
                Text(state.statusText)
                    .font(.caption).foregroundStyle(.orange)
                    .padding(8)
            }

            if state.results.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "text.badge.clock")
                        .font(.system(size: 28)).foregroundStyle(.tertiary)
                    Text(state.query.isEmpty
                         ? "No prompts captured yet.\nRun `promptistry backfill` to import history."
                         : "No matches")
                        .font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(state.results.enumerated()), id: \.element.id) { i, p in
                                row(p, selected: i == state.selection)
                                    .id(i)
                                    .onTapGesture {
                                        state.selection = i
                                        onCopy()
                                    }
                            }
                        }
                        .padding(6)
                    }
                    .onChange(of: state.selection) { sel in
                        withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(sel) }
                    }
                }
            }

            Divider()
            HStack {
                Text("↑↓ navigate   ⏎ copy   esc close")
                    .font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                if state.results.indices.contains(state.selection) {
                    let p = state.results[state.selection]
                    Text("\(p.occurrences)× · \(p.lastSeen.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
        .frame(width: 560, height: 480)
    }

    @ViewBuilder
    private func filterChip(_ tool: String?, label: String) -> some View {
        let active = state.toolFilter == tool
        Button {
            state.toolFilter = tool
        } label: {
            Text(label)
                .font(.caption)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(active ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.06))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func row(_ p: Prompt, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(p.text.split(separator: "\n").first.map(String.init) ?? p.text)
                .font(.system(size: 13))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Text(p.tool)
                    .font(.caption2).bold()
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(Capsule())
                if let proj = p.project {
                    Text((proj as NSString).lastPathComponent)
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text(p.lastSeen.formatted(.relative(presentation: .named)))
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }
}
