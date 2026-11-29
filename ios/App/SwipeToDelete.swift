import BraceletCore
import SwiftUI
import UIKit

/// Une carte qu'on glisse vers la gauche pour la supprimer : le geste suffit, sans bouton ni confirmation.
/// Le menu contextuel et l'action d'accessibilité font de même ; l'envoi est à l'appelant.
struct SwipeToDelete<Content: View>: View {
    let isDeleting: Bool
    let error: String?
    let requestDelete: () -> Void
    @ViewBuilder let content: Content
    /// Position pendant le glissement ; zéro au repos.
    @State private var offset: CGFloat = 0

    /// Assez loin pour supprimer au lâcher.
    private var armed: Bool { Double(offset) <= -SwipeReveal.deleteDistance }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content
                .contentShape(Rectangle())
                .contextMenu {
                    if !isDeleting {
                        Button(role: .destructive, action: requestDelete) { Label("Delete", systemImage: "trash") }
                    }
                }
                .disabled(isDeleting)
                .opacity(isDeleting ? 0.4 : 1)
                .overlay {
                    if isDeleting { ProgressView("Deleting…").tint(.white).textStyle(13, .bold) }
                }
                .accessibilityAction(named: "Delete") { if !isDeleting { requestDelete() } }
                .background { SwipeRecognizer(isEnabled: !isDeleting, changed: drag, ended: release) }
                .offset(x: offset)
                .background(alignment: .trailing) { if offset < 0 { trail } }
            if let error {
                Text(verbatim: error).textStyle(13, .regular, Theme.redBright)
            }
        }
        .sensoryFeedback(.impact, trigger: armed) { _, now in now }
    }

    /// La bande rouge découverte par la carte ; elle s'éclaire quand lâcher supprime.
    private var trail: some View {
        VStack(spacing: 5) {
            Image(systemName: armed ? "trash.fill" : "trash").font(.system(size: 18, weight: .semibold))
            if armed { Text("Release").font(.system(size: 12, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6) }
        }
        .foregroundStyle(.white)
        // Sur une carte dépliée, très haute, l'icône reste en haut, près du titre.
        .padding(.top, 22)
        .frame(width: max(-offset - 8, 0))
        .frame(maxHeight: .infinity, alignment: .top)
        .background(armed ? Theme.redBright : Theme.red, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .clipped()
        .accessibilityHidden(true)
    }

    private func drag(_ translation: CGFloat) {
        offset = CGFloat(SwipeReveal.offset(translation: Double(translation)))
    }

    /// `velocity` nil : geste annulé par le système, rien n'est supprimé.
    private func release(_ velocity: CGFloat?) {
        let delete = velocity.map { SwipeReveal.deletes(offset: Double(offset), velocityX: Double($0)) } ?? false
        withAnimation(.snappy(duration: 0.22)) { offset = 0 }
        if delete { requestDelete() }
    }
}

/// Un `DragGesture` SwiftUI peut bloquer le défilement d'une `ScrollView`. Ici, un `UIPanGestureRecognizer`
/// posé sur la vue défilante : il ne reçoit que les touches faites sur cette carte, et ne démarre que pour un
/// geste horizontal. Le défilement attend qu'il ait renoncé, ce qu'il fait dès qu'un geste part en vertical.
/// Quand il démarre, le toucher en cours est annulé : aucun bouton de la carte ne se déclenche.
private struct SwipeRecognizer: UIViewRepresentable {
    let isEnabled: Bool
    let changed: (CGFloat) -> Void
    let ended: (CGFloat?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        marker.coordinator = context.coordinator
        context.coordinator.marker = marker
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) {
        let coordinator = context.coordinator
        coordinator.changed = changed
        coordinator.ended = ended
        coordinator.pan.isEnabled = isEnabled
        marker.attach()
    }

    static func dismantleUIView(_ marker: Marker, coordinator: Coordinator) { coordinator.detach() }

    /// Occupe exactement la place de la carte (sans suivre son décalage) et sert de repère aux touches.
    final class Marker: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { coordinator?.detach() } else { attach() }
        }

        func attach() {
            guard window != nil, let coordinator else { return }
            var view = superview
            while let current = view, !(current is UIScrollView) { view = current.superview }
            if let scroll = view as? UIScrollView { coordinator.attach(to: scroll) }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var marker: UIView?
        var changed: (CGFloat) -> Void = { _ in }
        var ended: (CGFloat?) -> Void = { _ in }
        lazy var pan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handle))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            return pan
        }()

        func attach(to scroll: UIScrollView) {
            guard pan.view !== scroll else { return }
            detach()
            scroll.addGestureRecognizer(pan)
            scroll.panGestureRecognizer.require(toFail: pan)
        }

        func detach() { pan.view?.removeGestureRecognizer(pan) }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let marker, marker.window != nil else { return false }
            return marker.bounds.contains(touch.location(in: marker))
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            let velocity = pan.velocity(in: pan.view)
            return SwipeReveal.shouldBegin(velocityX: velocity.x, velocityY: velocity.y)
        }

        @objc private func handle() {
            switch pan.state {
            case .began, .changed: changed(pan.translation(in: pan.view).x)
            case .ended: ended(pan.velocity(in: pan.view).x)
            case .cancelled, .failed: ended(nil)
            default: break
            }
        }
    }
}
