import SwiftUI

private struct WorkspaceActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var workspaceActive: Bool {
        get { self[WorkspaceActiveKey.self] }
        set { self[WorkspaceActiveKey.self] = newValue }
    }
}

/// Keep the native table and its viewport alive after the workspace is first opened.
struct RetainedWorkspace<Content: View>: View {
    let active: Bool
    @ViewBuilder var content: () -> Content
    @State private var visited = false

    var body: some View {
        ZStack {
            if active || visited {
                content()
                    .environment(\.workspaceActive, active)
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
            }
        }
        .onAppear { if active { visited = true } }
        .onChange(of: active) { if $0 { visited = true } }
    }
}
