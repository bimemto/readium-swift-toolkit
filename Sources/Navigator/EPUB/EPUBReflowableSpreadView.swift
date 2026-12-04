//
//  Copyright 2025 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumInternal
import ReadiumShared
import UIKit
import WebKit

/// A view rendering a spread of resources with a reflowable layout.
final class EPUBReflowableSpreadView: EPUBSpreadView {
    private var topConstraint: NSLayoutConstraint!
    private var bottomConstraint: NSLayoutConstraint!

    private static let reflowableScript = loadScript(named: "readium-reflowable")

    required init(
        viewModel: EPUBNavigatorViewModel,
        spread: EPUBSpread,
        scripts: [WKUserScript],
        animatedLoad: Bool
    ) {
        super.init(
            viewModel: viewModel,
            spread: spread,
            scripts: [
                WKUserScript(source: Self.reflowableScript, injectionTime: .atDocumentStart, forMainFrameOnly: false),
            ],
            animatedLoad: animatedLoad
        )
    }

    override func clear() {
        super.clear()

        // Clean up go to continuations.
        for continuation in goToContinuations {
            continuation.resume()
        }
        goToContinuations.removeAll()
    }

    override func setupWebView() {
        super.setupWebView()

        // Configure scroll behavior based on mode
        let isVerticalScrollMode = viewModel.config.verticalScrollMode

        if isVerticalScrollMode {
            // Vertical scroll mode: Enable vertical scrolling, disable bounces for clean gesture pass-through
            scrollView.bounces = false
            scrollView.alwaysBounceVertical = false
            scrollView.alwaysBounceHorizontal = false
            scrollView.isPagingEnabled = false  // No paging within WebView
            scrollView.isScrollEnabled = true   // Enable vertical scrolling
        } else {
            // Horizontal pagination mode: Original behavior
            scrollView.bounces = false
            scrollView.alwaysBounceVertical = false
            scrollView.alwaysBounceHorizontal = false
            scrollView.isPagingEnabled = !viewModel.scroll
        }

        webView.translatesAutoresizingMaskIntoConstraints = false
        topConstraint = webView.topAnchor.constraint(equalTo: topAnchor)
        topConstraint.priority = .defaultHigh
        bottomConstraint = webView.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomConstraint.priority = .defaultHigh
        NSLayoutConstraint.activate([
            topConstraint, bottomConstraint,
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateContentInset()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateContentInset()
    }

    override func loadSpread() {
        guard spread.readingOrderIndices.count == 1 else {
            log(.error, "Only one document at a time can be displayed in a reflowable spread")
            return
        }
        let link = viewModel.readingOrder[spread.leading]
        let url = viewModel.url(to: link)
        webView.load(URLRequest(url: url.url))
    }

    override func applySettings() {
        super.applySettings()

        // Disables paginated mode if scroll is on.
        scrollView.isPagingEnabled = !viewModel.scroll

        // Reset page count so it gets recalculated after the layout change.
        chapterPageCount = nil

        updateContentInset()
    }

    private func updateContentInset() {
        let contentInset = delegate?.spreadViewContentInset(self) ?? .zero

        if viewModel.scroll {
            topConstraint.constant = 0
            bottomConstraint.constant = 0
            scrollView.contentInset = contentInset

        } else {
            topConstraint.constant = contentInset.top
            bottomConstraint.constant = -contentInset.bottom
            scrollView.contentInset = .zero
        }
    }

    override func convertPointToNavigatorSpace(_ point: CGPoint) -> CGPoint {
        var point = point
        if viewModel.scroll {
            if scrollView.contentOffset.x < 0 {
                point.x += abs(scrollView.contentOffset.x)
            }
            if scrollView.contentOffset.y < 0 {
                point.y += abs(scrollView.contentOffset.y)
            }
        }
        point.x += webView.frame.minX
        point.y += webView.frame.minY
        return point
    }

    override func convertRectToNavigatorSpace(_ rect: CGRect) -> CGRect {
        var rect = rect
        rect.origin = convertPointToNavigatorSpace(rect.origin)
        return rect
    }

    // MARK: - Location and progression

    override func progression(in index: ReadingOrder.Index) -> ClosedRange<Double> {
        guard
            spread.leading == index,
            let progression = progression
        else {
            return 0 ... 0
        }
        return progression
    }

    override func spreadDidLoad() async {
        if
            let link = viewModel.readingOrder.getOrNil(spread.leading),
            let linkJSON = serializeJSONString(link.json)
        {
            await evaluateScript("readium.link = \(linkJSON);")
        }

        // Short delay to let CSS/pagination settle before scrolling to the
        // target position. 50ms is sufficient on modern iPhones (the original
        // 200ms was sized for iPhone 5s). No JS polling — that adds overhead
        // by competing with the WebView's JS thread during page load.
        try? await Task.sleep(nanoseconds: 50_000_000) // 50ms

        let location = pendingLocation
        await go(to: pendingLocation)

        // Fetch page count eagerly so the first updateCurrentLocation() after
        // chapter load already includes pageCount (the JS progressionChanged
        // message arrives asynchronously and may not have been processed yet).
        await fetchInitialPageCount()
    }

    /// Queries the WebView for the current page count and stores it in
    /// `chapterPageCount` so it's available before the first location update.
    private func fetchInitialPageCount() async {
        // Let JS detect the layout mode; mirrors the logic in onScroll().
        let script = """
        (function(){
            var style = document.documentElement.style;
            var isScroll = style.getPropertyValue('--USER__view').trim() === 'readium-scroll-on';
            if (isScroll) {
                var vh = window.innerHeight;
                var sh = document.scrollingElement.scrollHeight;
                return vh > 0 ? Math.max(1, Math.ceil(sh / vh - 0.1)) : 1;
            } else {
                var vw = window.innerWidth;
                var sw = document.scrollingElement.scrollWidth;
                return vw > 0 ? Math.max(1, Math.round(sw / vw)) : 1;
            }
        })()
        """
        let result = await evaluateScript(script)
        if case let .success(value) = result, let pc = value as? Int, pc > 0 {
            chapterPageCount = pc
        }
    }

    override func go(to direction: EPUBSpreadView.Direction, options: NavigatorGoOptions) async -> Bool {
        guard !viewModel.scroll else {
            return await super.go(to: direction, options: options)
        }

        let factor: CGFloat = {
            switch direction {
            case .left:
                return -1
            case .right:
                return 1
            }
        }()

        let offsetX = scrollView.bounds.width * factor
        var newOffset = scrollView.contentOffset
        newOffset.x += offsetX
        let rounded = round(newOffset.x / offsetX) * offsetX
        newOffset.x = rounded
        // At least half a page must exist there: content a few points wider than
        // its last page (e.g. an absolutely positioned title page overflowing by the
        // page margin) is not one more page.
        guard newOffset.x >= 0, newOffset.x + scrollView.bounds.width / 2 < scrollView.contentSize.width else {
            return false
        }

        scrollView.setContentOffset(newOffset, animated: options.animated)

        // This delay is only used when turning pages in a single resource if
        // the page turn is animated. The delay is roughly the length of the
        // animation.
        // TODO: completion should be implemented using scroll view delegates
        try? await Task.sleep(seconds: 0.3)

        return true
    }

    /// Scrolls vertically within the chapter.
    /// Returns false when reaching top/bottom bounds, triggering snap to next/previous chapter.
    override func scrollVertical(to direction: EPUBSpreadView.VerticalDirection, options: NavigatorGoOptions) async -> Bool {
        let scrollView = self.scrollView

        // Edge case: Chapter shorter than screen height - can't scroll
        guard scrollView.contentSize.height > scrollView.bounds.height else {
            return false
        }

        // Calculate scroll amount (80% of screen height)
        let scrollAmount = scrollView.bounds.height * 0.8
        let factor: CGFloat = (direction == .up) ? -1 : 1

        var newOffset = scrollView.contentOffset
        newOffset.y += scrollAmount * factor

        // Calculate bounds
        let minY: CGFloat = 0
        let maxY = scrollView.contentSize.height - scrollView.bounds.height
        let tolerance: CGFloat = 10

        // Check if already at bounds
        let currentY = scrollView.contentOffset.y
        if direction == .up && currentY <= minY + tolerance {
            return false  // At top, trigger previous chapter
        }
        if direction == .down && currentY >= maxY - tolerance {
            return false  // At bottom, trigger next chapter
        }

        // Clamp to bounds
        newOffset.y = max(minY, min(maxY, newOffset.y))

        // Scroll within bounds
        scrollView.setContentOffset(newOffset, animated: options.animated)

        // Wait for animation to complete
        if options.animated {
            try? await Task.sleep(seconds: 0.3)
        }

        return true
    }

    // Location to scroll to in the resource once the page is loaded.
    private var pendingLocation: PageLocation = .start

    override func go(to location: PageLocation) async {
        guard isSpreadLoaded else {
            // Delays moving to the location until the document is loaded.
            pendingLocation = location

            await waitGoToCompletion()
            return
        }

        switch location {
        case let .locator(locator):
            await go(to: locator)
        case .start:
            await scroll(toProgression: 0)
        case .end:
            await scroll(toProgression: 1)
        }

        didCompleteGoTo()
    }

    private func waitGoToCompletion() async {
        await withCheckedContinuation { continuation in
            goToContinuations.append(continuation)
        }
    }

    private func didCompleteGoTo() {
        for cont in goToContinuations {
            cont.resume()
        }
        goToContinuations.removeAll()
    }

    private var goToContinuations: [CheckedContinuation<Void, Never>] = []

    @discardableResult
    private func go(to locator: Locator) async -> Bool {
        if !["", "#"].contains(locator.href.string) {
            guard
                let index = viewModel.readingOrder.firstIndexWithHREF(locator.href),
                spread.contains(index: index)
            else {
                log(.warning, "The locator's href is not in the spread")
                return false
            }
        }

        // Text, then element, then id, then progression: each falls back to the next, as on
        // Android. The visible-text highlight of a saved location doesn't always match the DOM
        // (it joins the pieces of a heading or a note with spaces), and stopping there left a
        // restore, a reload or "back" on page 1 of the resource.
        // The text match is fuzzy (hypothesis `matchQuote` allows quote.length / 2 errors, no
        // position hint): a saved visible-text quote that doesn't match the DOM exactly lands on
        // the first similar text of the resource and still reports success. Trust it only near
        // the saved progression; the cssSelector step re-runs the same match, so skip it too.
        // ponytail: progression check only; pass a `hint` into matchQuote (needs `make scripts`) if it falls short.
        if locator.text.highlight != nil, await scroll(toLocator: locator) {
            guard let target = locator.locations.progression, await !landed(near: target) else {
                return true
            }
            log(.warning, "Text match far from progression \(target), going by progression")
        } else if locator.locations.otherLocations["cssSelector"] != nil, await scroll(toLocator: locator) {
            // An element target, e.g. an EPUB CFI link (the JS resolves it without text).
            return true
        } else if let id = locator.locations.fragments.first, !id.isEmpty, await scroll(toTagID: id) {
            return true
        }
        
        let progression = locator.locations.progression ?? 0
        return await scroll(toProgression: progression)
    }

    /// Whether the current scroll position is within two pages (at least 5%) of `progression`.
    private func landed(near progression: Double) async -> Bool {
        let script = """
        (function() {
          var se = document.scrollingElement;
          var scroll = \(viewModel.scroll && !viewModel.verticalText);
          var size = scroll ? se.scrollHeight : se.scrollWidth;
          if (!size) { return null; }
          var at = scroll ? se.scrollTop : Math.abs(se.scrollLeft);
          var page = scroll ? window.innerHeight : window.innerWidth;
          return [at / size, page / size];
        })();
        """
        guard
            case let .success(value) = await evaluateScript(script),
            let pair = value as? [Double], pair.count == 2
        else {
            return true
        }
        return abs(pair[0] - progression) <= max(2 * pair[1], 0.05)
    }

    /// Scrolls at given progression (from 0.0 to 1.0)
    @discardableResult
    private func scroll(toProgression progression: Double) async -> Bool {
        guard progression >= 0, progression <= 1 else {
            log(.warning, "Scrolling to invalid progression \(progression)")
            return false
        }

        // Note: The JS layer does not take into account the scroll view's content inset. So it can't be used to reliably scroll to the top or the bottom of the page in scroll mode.
        if viewModel.scroll, !viewModel.verticalText, [0, 1].contains(progression) {
            var contentOffset = scrollView.contentOffset
            contentOffset.y = (progression == 0)
                ? -scrollView.contentInset.top
                : (scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
            scrollView.contentOffset = contentOffset
            return true
        } else {
            let dir = viewModel.readingProgression.rawValue
            await evaluateScript("readium.scrollToPosition(\'\(progression)\', \'\(dir)\')")
            return true
        }
    }

    /// Scrolls at the tag with ID `tagID`.
    @discardableResult
    private func scroll(toTagID tagID: String) async -> Bool {
        let result = await evaluateScript("readium.scrollToId(\'\(tagID)\');")
        switch result {
        case let .success(value):
            return (value as? Bool) ?? false
        case let .failure(error):
            log(.error, error)
            return false
        }
    }

    /// Scrolls at the snippet matching the given text context.
    @discardableResult
    private func scroll(toLocator locator: Locator) async -> Bool {
        guard let json = locator.jsonString else {
            return false
        }
        let result = await evaluateScript("readium.scrollToLocator(\(json));")
        switch result {
        case let .success(value):
            return (value as? Bool) ?? false
        case let .failure(error):
            log(.error, error)
            return false
        }
    }

    // MARK: - Progression

    // Current progression range in the page.
    private var progression: ClosedRange<Double>?
    // To check if a progression change was cancelled or not.
    private var previousProgression: ClosedRange<Double>?

    // Called by the javascript code to notify that scrolling ended.
    private func progressionDidChange(_ body: Any) {
        guard
            isSpreadLoaded,
            let body = body as? [String: Any],
            var firstProgression = body["first"] as? Double,
            var lastProgression = body["last"] as? Double
        else {
            return
        }
        precondition(firstProgression <= lastProgression)
        firstProgression = min(max(firstProgression, 0.0), 1.0)
        lastProgression = min(max(lastProgression, 0.0), 1.0)

        if let pc = body["pageCount"] as? Int, pc > 0, chapterPageCount == nil {
            // Only set when nil (initial load or after settings reset).
            // This prevents late image loads from causing page count jumps.
            chapterPageCount = pc
        }

        if previousProgression == nil {
            previousProgression = progression
        }
        progression = firstProgression ... lastProgression

        setNeedsNotifyPagesDidChange()
    }

    private func setNeedsNotifyPagesDidChange() {
        // Makes sure we always receive the "ending scroll" event.
        // ie. https://stackoverflow.com/a/1857162/1474476
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(notifyPagesDidChange), object: nil)
        perform(#selector(notifyPagesDidChange), with: nil, afterDelay: 0.3)
    }

    @objc private func notifyPagesDidChange() {
        guard previousProgression != progression else {
            return
        }
        previousProgression = nil
        delegate?.spreadViewPagesDidChange(self)
    }

    // MARK: - Scripts

    override func registerJSMessages() {
        super.registerJSMessages()
        registerJSMessage(named: "progressionChanged") { [weak self] in self?.progressionDidChange($0) }
    }

    // MARK: - WKNavigationDelegate

    override func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        super.webView(webView, didFinish: navigation)

        // Fixes https://github.com/readium/r2-navigator-swift/issues/141 by disabling the native
        // double-tap gesture.
        // It's an acceptable fix because reflowable resources are not supposed to handle double-tap
        // since there's no zooming capabilities. This doesn't prevent JavaScript to handle
        // double-tap manually.
        webView.removeDoubleTapGestureRecognizer()
    }

    // MARK: - UIScrollViewDelegate

    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        super.scrollViewDidScroll(scrollView)
        setNeedsNotifyPagesDidChange()
    }
}
