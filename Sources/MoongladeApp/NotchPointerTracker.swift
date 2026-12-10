import Combine
import Foundation

import MoongladeCore

struct NotchPointerSnapshot: Equatable {
    let isInside: Bool
    let revision: UInt
}

/// The AppKit hosting view owns one fixed tracking area for its entire
/// lifetime. SwiftUI observes its normalized result instead of replacing a
/// tracking area every time the hanging card changes height.
@MainActor
final class NotchPointerTracker: ObservableObject {
    @Published private(set) var snapshot = NotchPointerSnapshot(
        isInside: false,
        revision: 0
    )
    let hoverExpansionRequests = PassthroughSubject<DisplayPoint, Never>()
    private var reducer = PointerSampleReducer()

    @discardableResult
    func update(isInside: Bool, location: DisplayPoint) -> DisplayPoint {
        let reduction = reducer.reduce(isInside: isInside, location: location)
        if let containment = reduction.containmentChange {
            snapshot = NotchPointerSnapshot(
                isInside: containment.isInside,
                revision: containment.revision
            )
        }
        return reduction.location
    }

    func requestHoverExpansion(at location: DisplayPoint) {
        hoverExpansionRequests.send(location)
    }
}
