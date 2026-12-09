import SwiftUI

/// Book pages open by zooming out of the cover (or nook spine) that was
/// tapped, and shrink back into it on the way back. Each navigation stack
/// has its own namespace; a cover with no match on screen opens with the
/// usual push. The Mac keeps its plain transitions.
extension EnvironmentValues {
    @Entry var folioZoomNamespace: Namespace.ID? = nil
}

enum FolioZoom {
    static func id(_ local: UUID) -> String { "local-\(local.uuidString)" }
    static func id(_ book: HCBook) -> String { "hc-\(book.id)" }
}

extension View {
    /// Marks a cover as the place its book page zooms out of.
    func folioZoomSource(_ id: String) -> some View {
        modifier(FolioZoomSource(id: id))
    }

    /// A pushed page that zooms out of the cover with the same id.
    func folioZoomDestination(_ id: String, in namespace: Namespace.ID) -> some View {
        #if os(iOS)
        navigationTransition(.zoom(sourceID: id, in: namespace))
            .environment(\.folioZoomNamespace, namespace)
        #else
        environment(\.folioZoomNamespace, namespace)
        #endif
    }
}

private struct FolioZoomSource: ViewModifier {
    let id: String
    @Environment(\.folioZoomNamespace) private var namespace

    func body(content: Content) -> some View {
        #if os(iOS)
        if let namespace {
            content.matchedTransitionSource(id: id, in: namespace) { source in
                source.clipShape(RoundedRectangle(cornerRadius: 4))
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}
