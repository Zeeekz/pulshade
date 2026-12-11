import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Places on screen where a sideways drag belongs to what is under the finger (a slider, something being held), so
/// it never turns into a swipe to the next tab. In the window's coordinates.
@MainActor
final class SideSwipeZones {
    static let shared = SideSwipeZones()
    var frames: [String: CGRect] = [:]

    func holds(_ point: CGPoint) -> Bool {
        frames.values.contains { $0.contains(point) }
    }
}

extension View {
    /// A sideways drag that starts on this view stays with it: it doesn't move to the next tab.
    func keepsSidewaysDrags(_ id: String) -> some View {
        #if os(iOS)
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SideSwipeZones.shared.frames[id] = $0 }
            .onDisappear { SideSwipeZones.shared.frames[id] = nil }
        #else
        self
        #endif
    }
}

#if os(iOS)
/// Sideways swipes on the main screen, under the finger the whole way, as on Instagram: right from the chats brings
/// the story camera across, and left or right anywhere else moves to the tab beside this one.
///
/// SwiftUI's tabs can't be dragged, so this works on the tab bar controller underneath them: one pan gesture on its
/// view, which drives the camera's slide or an interactive transition between two tabs. The tabs themselves, what is
/// open in them and the tab bar stay exactly as iOS keeps them.
struct SideSwipe: UIViewRepresentable {
    var slide: CameraSlide
    /// Which tab SwiftUI has selected, and how to select another.
    var selected: Int
    var select: (Int) -> Void
    /// False while something on screen has the sideways drags to itself (a chat is open, chats are being picked).
    var allowed: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.coordinator = context.coordinator
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        let c = context.coordinator
        c.slide = slide
        c.selected = selected
        c.select = select
        c.allowed = allowed
        probe.attach()
    }

    static func dismantleUIView(_ probe: Probe, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Probe: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        func attach() {
            guard let window else { return }
            coordinator?.attach(in: window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate, UITabBarControllerDelegate {
        var slide: CameraSlide?
        var selected = 0
        var select: (Int) -> Void = { _ in }
        var allowed: () -> Bool = { true }

        private weak var controller: UITabBarController?
        /// Whoever was the tab bar controller's delegate (SwiftUI): everything this doesn't answer itself goes on to it.
        private weak var original: UITabBarControllerDelegate?
        private lazy var pan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.name = "pulshade.sideswipe"
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            return pan
        }()
        /// The view the finger came down on.
        private weak var touched: UIView?

        private enum Mode: Equatable {
            case none, camera
            case tab(from: Int, to: Int)
        }
        /// What the swipe about to begin will do, decided as it begins, and what the one under way is doing.
        private var planned = Mode.none
        private var mode = Mode.none
        private var interaction: UIPercentDrivenInteractiveTransition?
        private var animator: SlideAnimator?

        // MARK: Finding the tabs

        func attach(in window: UIWindow) {
            guard let found = controller ?? Self.tabController(under: window.rootViewController) else { return }
            controller = found
            if pan.view !== found.view { found.view.addGestureRecognizer(pan) }
            stand(in: found)
        }

        func detach() {
            pan.view?.removeGestureRecognizer(pan)
            if let controller, controller.delegate === self { controller.delegate = original }
        }

        private static func tabController(under root: UIViewController?) -> UITabBarController? {
            guard let root else { return nil }
            if let tabs = root as? UITabBarController { return tabs }
            for child in root.children {
                if let tabs = tabController(under: child) { return tabs }
            }
            return nil
        }

        /// Becomes the tab bar controller's delegate, keeping the one it had: only the two questions about moving
        /// between tabs are answered here.
        private func stand(in controller: UITabBarController) {
            guard controller.delegate !== self else { return }
            original = controller.delegate
            controller.delegate = self
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (original?.responds(to: selector) ?? false)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            if let original, original.responds(to: selector) { return original }
            return super.forwardingTarget(for: selector)
        }

        func tabBarController(_ tabBarController: UITabBarController,
                              animationControllerForTransitionFrom fromVC: UIViewController,
                              to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
            // Only a swipe slides: a tap on the tab bar changes tab the way it always has.
            guard interaction != nil, case let .tab(from, to) = mode else {
                return original?.tabBarController?(tabBarController, animationControllerForTransitionFrom: fromVC, to: toVC)
            }
            let slider = SlideAnimator(forward: to > from)
            slider.ended = { [weak self] completed in self?.transitionEnded(completed) }
            animator = slider
            return slider
        }

        func tabBarController(_ tabBarController: UITabBarController,
                              interactionControllerFor animationController: UIViewControllerAnimatedTransitioning)
            -> UIViewControllerInteractiveTransitioning? {
            if let animator, animationController === animator { return interaction }
            return original?.tabBarController?(tabBarController, interactionControllerFor: animationController)
        }

        // MARK: Whose swipe it is

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touched = touch.view
            guard let controller else { return false }
            // Never from the tab bar itself.
            let bar = controller.tabBar
            if bar.window != nil, !bar.isHidden, bar.convert(bar.bounds, to: nil).contains(touch.location(in: nil)) { return false }
            var view = touch.view
            while let current = view, current !== controller.view {
                if current is UITabBar { return false }
                view = current.superview
            }
            return true
        }

        /// Scrolling up and down carries on beside this until a swipe takes hold; then everything else under the
        /// finger is stopped (`quietOthers`).
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            planned = plan()
            return planned != .none
        }

        private func plan() -> Mode {
            guard let controller, let slide, mode == .none, interaction == nil, animator == nil else { return .none }
            let speed = pan.velocity(in: controller.view)
            // Plainly sideways: anything steeper is a scroll.
            guard abs(speed.x) > abs(speed.y) * 1.3 else { return .none }
            guard allowed(), slide.progress == nil || slide.progress == 0, !slide.dragging,
                  controller.presentedViewController == nil, controller.transitionCoordinator == nil,
                  !Self.hasPushed(controller) else { return .none }
            // Not from something that moves sideways itself: a row of stories, a slider, a text box.
            var view = touched
            while let current = view, current !== controller.view {
                if let scroll = current as? UIScrollView, scroll.contentSize.width > scroll.bounds.width + 1 { return .none }
                if current is UIControl || current is UITextView { return .none }
                view = current.superview
            }
            let point = pan.location(in: nil)
            guard !SideSwipeZones.shared.holds(point) else { return .none }
            let index = controller.selectedIndex
            let count = Self.tabCount(controller)
            guard index != NSNotFound, index < count else { return .none }
            if speed.x > 0 {
                return index == 0 ? .camera : .tab(from: index, to: index - 1)
            }
            guard index < count - 1 else { return .none }
            // On the chats, a swipe left on a chat is that chat's own (Delete, Archive).
            if index == 0, slide.rowUnder(point) { return .none }
            return .tab(from: index, to: index + 1)
        }

        /// How many tabs there are. SwiftUI's tabs are listed as `tabs`, not as view controllers.
        private static func tabCount(_ controller: UITabBarController) -> Int {
            max(controller.tabs.count, controller.viewControllers?.count ?? 0)
        }

        /// Whether a page is open over the first one in the tab that's showing: there, a swipe from the edge is "back".
        private static func hasPushed(_ root: UIViewController) -> Bool {
            if let stack = root as? UINavigationController, stack.viewControllers.count > 1,
               stack.viewIfLoaded?.window != nil { return true }
            return root.children.contains { hasPushed($0) }
        }

        /// Stops everything else that was following this finger (a scroll, a press on a button, a row's own swipe),
        /// so the page doesn't also scroll and nothing is tapped when the finger lifts.
        private func quietOthers() {
            var view = touched
            while let current = view, !(current is UIWindow) {
                for other in current.gestureRecognizers ?? [] where other !== pan && other.isEnabled {
                    other.isEnabled = false
                    other.isEnabled = true
                }
                view = current.superview
            }
        }

        // MARK: Following the finger

        @objc private func panned(_ pan: UIPanGestureRecognizer) {
            guard let controller, let slide else { return }
            let width = max(controller.view.bounds.width, 1)
            switch pan.state {
            case .began:
                quietOthers()
                // From here, not from where the finger first touched: the page starts under the finger, with no jump.
                pan.setTranslation(.zero, in: controller.view)
                begin(planned, in: controller, slide: slide)
            case .changed:
                let dx = pan.translation(in: controller.view).x
                switch mode {
                case .camera:
                    slide.progress = min(max(dx / width, 0), 1)
                case let .tab(from, to):
                    interaction?.update(min(max((to > from ? -dx : dx) / width, 0), 0.999))
                case .none:
                    break
                }
            case .ended, .cancelled, .failed:
                let dx = pan.translation(in: controller.view).x
                let speed = pan.state == .ended ? pan.velocity(in: controller.view).x : 0
                finish(dx: dx, speed: speed, width: width, cancelled: pan.state != .ended, slide: slide)
            default:
                break
            }
        }

        private func begin(_ planned: Mode, in controller: UITabBarController, slide: CameraSlide) {
            switch planned {
            case .none:
                break
            case .camera:
                controller.view.endEditing(true)
                mode = .camera
                slide.dragging = true
                slide.progress = 0
            case let .tab(_, to):
                controller.view.endEditing(true)
                stand(in: controller)
                mode = planned
                slide.dragging = true
                let driver = UIPercentDrivenInteractiveTransition()
                interaction = driver
                // iOS asks for the animation as the tab changes; the finger then moves it.
                controller.selectedIndex = to
                guard animator != nil else {
                    // iOS changed tab at once instead: the swipe has done what it was for.
                    interaction = nil
                    mode = .none
                    slide.dragging = false
                    select(to)
                    return
                }
                select(to)
            }
        }

        private func finish(dx: CGFloat, speed: CGFloat, width: CGFloat, cancelled: Bool, slide: CameraSlide) {
            switch mode {
            case .none:
                break
            case .camera:
                mode = .none
                let progress = min(max(dx / width, 0), 1)
                // Where a flick would carry it: past half way, it opens.
                let open = !cancelled && progress + speed / width * 0.18 > 0.5
                if open { Haptics.tick() }
                slide.settle(open: open, speed: speed / width)
            case let .tab(from, to):
                let forward = to > from
                let done = min(max((forward ? -dx : dx) / width, 0), 1)
                let along = (forward ? -speed : speed) / width
                let go = !cancelled && done + along * 0.18 > 0.5
                guard let interaction else { transitionEnded(false); return }
                // Carries on at the finger's speed and eases to a stop.
                let left = max(go ? 1 - done : done, 0.05)
                let push = min(max((go ? along : -along) / left, 0), 12)
                interaction.timingCurve = UISpringTimingParameters(dampingRatio: 1, initialVelocity: CGVector(dx: push, dy: push))
                interaction.completionSpeed = 1
                if go { Haptics.tick(); interaction.finish() } else { interaction.cancel() }
            }
        }

        /// The slide between two tabs is over: it either arrived or went back.
        private func transitionEnded(_ completed: Bool) {
            let was = mode
            interaction = nil
            animator = nil
            mode = .none
            slide?.dragging = false
            slide?.swipeEnded = Date()
            if !completed, case let .tab(from, _) = was { select(from) }
        }
    }
}

/// One tab sliding out as the one beside it slides in, at a steady rate so it stays under the finger.
private final class SlideAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let forward: Bool
    var ended: ((Bool) -> Void)?
    private var running: UIViewPropertyAnimator?

    init(forward: Bool) { self.forward = forward }

    func transitionDuration(using context: UIViewControllerContextTransitioning?) -> TimeInterval { 0.38 }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        interruptibleAnimator(using: context).startAnimation()
    }

    func interruptibleAnimator(using context: UIViewControllerContextTransitioning) -> UIViewImplicitlyAnimating {
        if let running { return running }
        let container = context.containerView
        let from = context.view(forKey: .from)
        let to = context.view(forKey: .to)
        let width = container.bounds.width
        if let to {
            if let target = context.viewController(forKey: .to) {
                let frame = context.finalFrame(for: target)
                to.frame = frame.isEmpty ? container.bounds : frame
            }
            container.addSubview(to)
            to.transform = CGAffineTransform(translationX: forward ? width : -width, y: 0)
        }
        let animation = UIViewPropertyAnimator(duration: transitionDuration(using: context), curve: .linear) {
            from?.transform = CGAffineTransform(translationX: self.forward ? -width : width, y: 0)
            to?.transform = .identity
        }
        animation.addCompletion { _ in
            from?.transform = .identity
            to?.transform = .identity
            let completed = !context.transitionWasCancelled
            if !completed { to?.removeFromSuperview() }
            context.completeTransition(completed)
        }
        running = animation
        return animation
    }

    func animationEnded(_ transitionCompleted: Bool) {
        running = nil
        ended?(transitionCompleted)
    }
}
#endif
