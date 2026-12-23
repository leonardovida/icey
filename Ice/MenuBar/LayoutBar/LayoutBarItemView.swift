//
//  LayoutBarItemView.swift
//  Ice
//

import Cocoa
import Combine

// MARK: - LayoutBarItemView

/// A view that displays an image in a menu bar layout view.
final class LayoutBarItemView: NSView {
    private weak var appState: AppState?

    private var cancellables = Set<AnyCancellable>()

    /// The item that the view represents.
    let item: MenuBarItem

    /// Temporary information that the item view retains when it is moved outside
    /// of a layout view.
    ///
    /// When the item view is dragged outside of a layout view, this property is set
    /// to hold the layout view's container view, as well as the index of the item
    /// view in relation to the container's other items. Upon being inserted into a
    /// new layout view, these values are removed. If the item is dropped outside of
    /// a layout view, these values are used to reinsert the item view in its original
    /// layout view.
    var oldContainerInfo: (container: LayoutBarContainer, index: Int)?

    /// A Boolean value that indicates whether the item view is currently inside a container.
    var hasContainer = false

    /// The container the item view was in when its current dragging session began.
    ///
    /// The container stops setting its arranged views for the length of the session.
    /// Only the container that accepts the drop turned this back on, so dragging an
    /// item to another section left the section it came from frozen: it stopped
    /// showing new, removed and moved items until the settings pane was reopened
    /// (jordanbaird/Ice#283, jordanbaird/Ice#300).
    private weak var draggingSourceContainer: LayoutBarContainer?

    /// A Boolean value that indicates whether the item view's dragging session
    /// is in progress.
    private var isInDraggingSession = false

    /// The image displayed inside the view.
    private var cachedImage: MenuBarItemImageCache.CapturedImage? {
        didSet {
            if let image = cachedImage {
                let size = image.scaledSize
                setFrameSize(CGSize(width: min(size.width, Self.maxWidth), height: size.height))
            } else {
                setFrameSize(.zero)
            }
            needsDisplay = true
        }
    }

    /// A Boolean value that indicates whether the item view is a dragging placeholder.
    ///
    /// If this value is `true`, the item view does not draw its image.
    var isDraggingPlaceholder = false {
        didSet {
            needsDisplay = true
        }
    }

    /// A Boolean value that indicates whether the view is enabled.
    var isEnabled = true {
        didSet {
            needsDisplay = true
        }
    }

    /// A Boolean value that indicates whether the view last drew the warning
    /// that the item's process is unresponsive.
    private var isShowingUnresponsiveWarning = false

    /// The widest an item is drawn, in points.
    private static let maxWidth: CGFloat = 300

    /// Creates a view that displays the given menu bar item.
    init(appState: AppState, item: MenuBarItem) {
        self.item = item
        self.appState = appState

        // Set the frame to the item's size, with the width capped. Apps such as
        // BetterTouchTool hide items with an item of their own that is
        // thousands of points wide, which made the layout pane scroll for
        // screens (jordanbaird/Ice#379, #313). No real item is that wide.
        let size = CGSize(width: min(item.bounds.width, Self.maxWidth), height: item.bounds.height)
        super.init(frame: CGRect(origin: .zero, size: size))
        unregisterDraggedTypes()

        self.toolTip = item.displayName
        if #available(macOS 27.0, *) {
            // Lets Scripts/macos27/verify-layout.sh find the item.
            setAccessibilityElement(true)
            setAccessibilityRole(.image)
            setAccessibilityLabel(item.displayName)
        }
        self.isEnabled = item.isMovable
        if #available(macOS 27.0, *), !item.isControlItem {
            // macOS 27 hides whole applications by bundle identifier, and always keeps
            // the system items, so anything else cannot change section.
            if !item.canBeHidden {
                self.isEnabled = false
                self.toolTip = String(localized: "\(item.displayName) — macOS always shows this item")
            } else if item.sourceApplication?.bundleIdentifier == nil {
                self.isEnabled = false
                self.toolTip = String(localized: "\(item.displayName) — cannot be hidden on this version of macOS")
            }
        }
        if #available(macOS 27.0, *), item.tag == .visibleControlItem {
            // macOS 27 orders the bar itself, and a drop of the Ice icon changes nothing.
            self.isEnabled = false
            self.toolTip = String(localized: "\(item.displayName) — macOS places this item on this version of macOS")
        }

        configureCancellables()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        if let appState {
            appState.imageCache.$images
                .sink { [weak self] images in
                    guard let self, let cachedImage = images[item.tag] else {
                        return
                    }
                    self.cachedImage = cachedImage
                }
                .store(in: &c)

            // The view used to redraw after every update of the image cache,
            // which kept the unresponsive warning current. The images are now
            // only published when they change, so check the warning instead,
            // and redraw only if it changed.
            appState.imageCache.updates
                .sink { [weak self] in
                    guard
                        let self,
                        let appState = self.appState,
                        !needsDisplay,
                        !isDraggingPlaceholder,
                        appState.imageCache.images[item.tag] != nil
                    else {
                        return
                    }
                    if Bridging.isProcessUnresponsive(item.ownerPID) != isShowingUnresponsiveWarning {
                        needsDisplay = true
                    }
                }
                .store(in: &c)

            if #available(macOS 27.0, *), item.tag == .visibleControlItem {
                // Redraw the Ice icon when the user picks another icon, or when it switches
                // between its shown and hidden images. Wait a turn of the main queue, so the
                // control item has updated its button first.
                let state = appState.menuBarManager.section(withName: .visible)?.controlItem.$state
                    .map { _ in () }
                    .eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()
                appState.settings.general.$iceIcon
                    .map { _ in () }
                    .merge(with: state)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] in
                        self?.updateControlItemImage()
                    }
                    .store(in: &c)
            }
        }

        cancellables = c
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if #available(macOS 27.0, *) {
            updateControlItemImage()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if #available(macOS 27.0, *) {
            updateControlItemImage()
        }
    }

    /// Draws the Ice icon from its button's image.
    ///
    /// macOS 27 captures no image of Ice's own items, so the Ice icon had no image,
    /// was zero points wide, and could not be seen in the layout.
    @available(macOS 27.0, *)
    private func updateControlItemImage() {
        guard
            item.tag == .visibleControlItem,
            let image = appState?.menuBarManager.section(withName: .visible)?.controlItem.buttonImage,
            image.size.width > 0,
            image.size.height > 0
        else {
            return
        }
        // The item's own frame when it is sensible, or the image with some padding.
        let padding: CGFloat = 10
        let size = CGSize(
            width: max(item.bounds.width, image.size.width + padding),
            height: max(item.bounds.height, image.size.height)
        )
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        guard
            size.width.isFinite,
            size.height.isFinite,
            size.width <= Self.maxWidth,
            let pixelsWide = Int(exactly: (size.width * scale).rounded(.up)),
            let pixelsHigh = Int(exactly: (size.height * scale).rounded(.up)),
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelsWide,
                pixelsHigh: pixelsHigh,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ),
            let context = NSGraphicsContext(bitmapImageRep: rep)
        else {
            return
        }
        rep.size = size

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let imageRect = CGRect(
                x: ((size.width - image.size.width) / 2).rounded(),
                y: ((size.height - image.size.height) / 2).rounded(),
                width: image.size.width,
                height: image.size.height
            )
            image.draw(in: imageRect)
            if image.isTemplate {
                // A template image draws black. Tint it like the other text in the pane.
                NSColor.labelColor.set()
                imageRect.fill(using: .sourceAtop)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = rep.cgImage else {
            return
        }
        cachedImage = MenuBarItemImageCache.CapturedImage(cgImage: cgImage, scale: scale)
    }

    /// Provides an alert to display when the item view is disabled.
    func provideAlertForDisabledItem() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Menu bar item is not movable.")
        alert.informativeText = String(localized: "macOS prohibits \"\(item.displayName)\" from being moved.")
        return alert
    }

    /// Provides an alert to display when a menu bar item is unresponsive.
    func provideAlertForUnresponsiveItem() -> NSAlert {
        let alert = provideAlertForDisabledItem()
        alert.informativeText = String(localized: "\(item.displayName) is unresponsive. Until it is restarted, it cannot be moved. Movement of other menu bar items may also be affected until this is resolved.")
        return alert
    }

    override func draw(_ dirtyRect: NSRect) {
        isShowingUnresponsiveWarning = false
        if !isDraggingPlaceholder {
            cachedImage?.nsImage.draw(
                in: bounds,
                from: .zero,
                operation: .sourceOver,
                fraction: isEnabled ? 1.0 : 0.67
            )
            if Bridging.isProcessUnresponsive(item.ownerPID) {
                isShowingUnresponsiveWarning = true
                let warningImage = NSImage.warning
                let width: CGFloat = 15
                let scale = width / warningImage.size.width
                let size = CGSize(
                    width: width,
                    height: warningImage.size.height * scale
                )
                warningImage.draw(
                    in: CGRect(
                        x: bounds.maxX - size.width,
                        y: bounds.minY,
                        width: size.width,
                        height: size.height
                    )
                )
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)

        guard isEnabled else {
            let alert = provideAlertForDisabledItem()
            alert.runModal()
            return
        }

        guard !Bridging.isProcessUnresponsive(item.ownerPID) else {
            let alert = provideAlertForUnresponsiveItem()
            alert.runModal()
            return
        }

        // Data doesn't matter, but we do need to set the type.
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setData(Data(), forType: .layoutBarItem)

        let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        draggingItem.setDraggingFrame(bounds, contents: cachedImage?.nsImage)

        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }
}

// MARK: LayoutBarItemView: NSDraggingSource
extension LayoutBarItemView: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .move
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        // make sure the container doesn't update its arranged views and that items
        // aren't arranged during a dragging session
        if let container = superview as? LayoutBarContainer {
            container.canSetArrangedViews = false
            draggingSourceContainer = container
        }

        isInDraggingSession = true

        // prevent the dragging image from animating back to its original location
        session.animatesToStartingPositionsOnCancelOrFail = false

        // async to prevent the view from disappearing before the dragging image appears;
        // skipped if the session has already ended, which would otherwise leave the view
        // blank for as long as it exists
        DispatchQueue.main.async {
            guard self.isInDraggingSession else {
                return
            }
            self.isDraggingPlaceholder = true
        }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        defer {
            // always remove container info at the end of a session
            oldContainerInfo = nil

            // let the container the drag started in update again; the container that
            // accepted the drop, if any, does the same in `performDragOperation(_:)`
            if let container = draggingSourceContainer {
                draggingSourceContainer = nil
                DispatchQueue.main.async {
                    container.canSetArrangedViews = true
                }
            }
        }

        isInDraggingSession = false

        // since the session's `animatesToStartingPositionsOnCancelOrFail` property was
        // set to false when the session began (above), there is no delay between the user
        // releasing the dragging item and this method being called; thus, `isDraggingPlaceholder`
        // only needs to be updated here; if we ever decide we want animation, it may also
        // need to be updated inside `performDragOperation(_:)` on `LayoutBarPaddingView`
        isDraggingPlaceholder = false

        // if the drop occurs outside of a container, reinsert the view into its original
        // container at its original index
        if !hasContainer {
            guard let (container, index) = oldContainerInfo else {
                return
            }
            container.shouldAnimateNextLayoutPass = false
            container.arrangedViews.insert(self, at: index)
        }
    }
}

extension LayoutBarItemView: NSAccessibilityLayoutItem { }

// MARK: Layout Bar Item Pasteboard Type
extension NSPasteboard.PasteboardType {
    static let layoutBarItem = Self("\(Constants.bundleIdentifier).layout-bar-item")
}
