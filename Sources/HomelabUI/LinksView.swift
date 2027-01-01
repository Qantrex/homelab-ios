import HomelabDesign
import HomelabKit
import SwiftUI

/// Links (feature `services`, `GET /services`): every web page the server lists, one panel per group, with a search
/// field. A sheet from the Actions tab's Start grid and `homelab://links`. The list is the server's, so a new link
/// needs no new build; it is asked for again each time the screen opens. A link on a machine that isn't always on
/// (`runs_on`) is asked whether it answers, and says "PC is off" when it doesn't.
struct LinksView: View {
    let model: AppModel
    let server: ServerConfig
    @State private var query = ""
    @State private var failure: APIError?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private var groups: [LinkList.Group] { LinkList.groups(model.selectedStatus.services, query: query) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.section) {
                    if let failure {
                        ErrorBanner(error: failure, snapshotAge: nil) { Task { await reload() } }
                    }
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: Space.titleToPanel) {
                            SectionTitle(text: "\(group.name)")   // interpolated: the server's text is no key and no Markdown
                            LinkRows(links: group.links, model: model)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .rowsPanel()
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .screenBackground()
            .overlay {
                if groups.isEmpty && failure == nil {
                    if query.isEmpty {
                        Placeholder(title: "No links", symbol: "square.grid.2x2", message: "This server lists no links.")
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .refreshable { await reload() }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a link")
            .autocorrectionDisabled()
            .navigationTitle("Links")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .task { await reload() }
            // Back from Safari, or from switching the PC on: what was off may answer now.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await model.checkLinks(on: server) } }
            }
        }
        .tint(Palette.accent)
    }

    private func reload() async {
        async let known: Void = model.checkLinks(on: server)   // the known links at once, not after the list
        failure = await model.reloadServices(on: server)
        await known
        await model.checkLinks(on: server)
    }
}

/// What makes Lab ask its links again.
private struct Check: Equatable {
    let services: [Service]
    let state: Date?
}

/// Lab's Services block: the same rows in one panel, a group's name as a small heading when there are several.
struct ServicesSection: View {
    let model: AppModel

    var body: some View {
        let groups = LinkList.groups(model.selectedStatus.services)
        VStack(alignment: .leading, spacing: Space.titleToPanel) {
            SectionTitle(text: "Services")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { gi, group in
                    if groups.count > 1 {
                        Text(group.name).font(.footnote).foregroundStyle(Palette.secondary)
                            .padding(.horizontal, 16).padding(.top, gi == 0 ? 16 : 20).padding(.bottom, 4)
                    }
                    LinkRows(links: group.links, model: model)
                }
                if groups.count > 1 { Color.clear.frame(height: 4) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        // With every new state, so "PC is off" is never older than the rest of Lab.
        .task(id: Check(services: model.selectedStatus.services, state: model.selectedStatus.snapshot?.fetched)) {
            if let server = model.selected { await model.checkLinks(on: server) }
        }
    }
}

/// Link rows split by separators: symbol, name, and for a machine that doesn't answer its note in grey.
private struct LinkRows: View {
    let links: [Service]
    let model: AppModel
    @Environment(\.openURL) private var openURL
    @Environment(\.hyper) private var hyper
    /// Grows with the text, or the symbols run into the names at the accessibility sizes.
    @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 24

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(links.enumerated()), id: \.element.id) { i, link in
                if i > 0 { Divider().overlay(Palette.line).padding(.leading, symbolWidth + 28) }
                row(link)
                if hyper != nil {
                    HyperNote(lines: Hyper.service(link), fact: Hyper.Fact(.row, ["title": link.name, "value": link.group ?? ""], seed: link.id))
                        .padding(.horizontal, 16).padding(.bottom, 8)
                }
            }
        }
    }

    /// "PC is off", or nil. The row still opens its page: the check may be older than the PC's start.
    private func note(_ link: Service) -> String? {
        guard let machine = link.runsOn, let state = model.linkStates[link.id] else { return nil }
        let status = model.selectedStatus
        return state.note(machine: machine, serverAnswers: status.error == nil && status.snapshot != nil)
    }

    private func row(_ link: Service) -> some View {
        let note = note(link)
        return Button {
            openURL(link.url)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: Symbols.safe(link.icon, fallback: "globe"))
                    .foregroundStyle(note == nil ? Palette.secondary : Palette.tertiary)
                    .frame(width: symbolWidth).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: link.name).font(Typo.body)
                        .foregroundStyle(note == nil ? Palette.text : Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let note {
                        Text(verbatim: note).font(Typo.meta).foregroundStyle(Palette.secondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(Palette.tertiary).accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(link.url.host ?? ""))
    }
}
