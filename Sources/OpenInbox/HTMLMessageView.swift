import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct HTMLMessageView: View {
    let html: String
    let allowRemoteImages: Bool
    var fallbackText: String?
    var earlierSenders: [String] = []

    @Environment(\.colorScheme) private var colorScheme
    @State private var contentHeight: CGFloat = 72
    @State private var unavailable = false
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var bodyFontSize = 16.0
    #else
    private let bodyFontSize = 14.0
    #endif

    var body: some View {
        ZStack(alignment: .topLeading) {
            HTMLWebView(
                html: html, allowRemoteImages: allowRemoteImages, prefersDark: colorScheme == .dark,
                earlierSenders: earlierSenders, bodyFontSize: bodyFontSize,
                height: $contentHeight, unavailable: $unavailable
            )
                .frame(height: unavailable ? 1 : contentHeight)
                .opacity(unavailable ? 0 : 1)
                .accessibilityHidden(unavailable)
            if unavailable {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Formatted view unavailable")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if let fallbackText, !fallbackText.isEmpty { PlainMessageBody(text: fallbackText) }
                }
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
private struct HTMLWebView {
    let html: String
    let allowRemoteImages: Bool
    let prefersDark: Bool
    let earlierSenders: [String]
    let bodyFontSize: Double
    @Binding var height: CGFloat
    @Binding var unavailable: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeWebView(coordinator: Coordinator) -> MessageWebView {
        let content = WKUserContentController()
        content.add(coordinator, contentWorld: Coordinator.layoutWorld, name: Coordinator.heightHandler)
        content.addUserScript(WKUserScript(
            source: Coordinator.layoutScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: Coordinator.layoutWorld
        ))

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController = content
        let view = MessageWebView(frame: .zero, configuration: configuration)
        view.allowsLinkPreview = false
        view.allowsBackForwardNavigationGestures = false
        view.navigationDelegate = coordinator
        view.uiDelegate = coordinator
        #if os(iOS)
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.bounces = false
        view.scrollView.isDirectionalLockEnabled = true
        view.scrollView.isScrollEnabled = false
        #endif
        return view
    }

    func updateWebView(_ view: MessageWebView, coordinator: Coordinator) {
        coordinator.height = $height
        coordinator.unavailable = $unavailable
        coordinator.render(
            html, allowRemoteImages: allowRemoteImages, prefersDark: prefersDark,
            earlierSenders: earlierSenders, bodyFontSize: bodyFontSize, in: view
        )
    }

    static func dismantleWebView(_ view: MessageWebView, coordinator: Coordinator) {
        coordinator.cancel()
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(
            forName: Coordinator.heightHandler, contentWorld: Coordinator.layoutWorld
        )
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        static let heightHandler = "openInboxMeasure"
        static let layoutWorld = WKContentWorld.world(name: "OpenInboxMessageLayout")
        private static let maximumHeight: CGFloat = 32_000

        var height: Binding<CGFloat>?
        var unavailable: Binding<Bool>?
        private var renderTask: Task<Void, Never>?
        private var markup: String?
        private var allowsRemote = false
        private var darkAppearance = false
        private var previousSenders: [String] = []
        private var textSize = 0.0
        private var documentID = ""
        private var expectsBlankNavigation = false
        private var documentNavigation: WKNavigation?

        func render(
            _ html: String, allowRemoteImages: Bool, prefersDark: Bool = false,
            earlierSenders: [String], bodyFontSize: Double, in view: MessageWebView
        ) {
            guard markup != html || allowsRemote != allowRemoteImages || darkAppearance != prefersDark ||
                previousSenders != earlierSenders || textSize != bodyFontSize else { return }
            markup = html
            allowsRemote = allowRemoteImages
            darkAppearance = prefersDark
            previousSenders = earlierSenders
            textSize = bodyFontSize
            cancel()
            view.stopLoading()
            let id = UUID().uuidString
            documentID = id

            renderTask = Task { [weak self, weak view] in
                guard let ruleList = await MessageResourcePolicy.rules(allowRemoteImages: allowRemoteImages) else {
                    if let self, self.documentID == id, !Task.isCancelled {
                        self.unavailable?.wrappedValue = true
                    }
                    return
                }
                guard let self, let view, self.documentID == id, !Task.isCancelled else { return }
                let content = view.configuration.userContentController
                content.removeAllContentRuleLists()
                content.add(ruleList)
                self.unavailable?.wrappedValue = false
                self.expectsBlankNavigation = true
                self.documentNavigation = view.loadHTMLString(
                    Self.document(
                        html, allowRemoteImages: allowRemoteImages, prefersDark: prefersDark,
                        earlierSenders: earlierSenders, bodyFontSize: bodyFontSize, id: id
                    ),
                    baseURL: nil
                )
            }
        }

        func cancel() {
            renderTask?.cancel()
            expectsBlankNavigation = false
            documentNavigation = nil
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            if expectsBlankNavigation, action.navigationType == .other,
               action.targetFrame?.isMainFrame == true, action.request.url?.absoluteString == "about:blank" {
                expectsBlankNavigation = false
                decisionHandler(.allow)
                return
            }

            decisionHandler(.cancel)
            openUserLink(action)
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
        ) {
            if response.isForMainFrame && response.response.url?.absoluteString == "about:blank" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }

        func webView(
            _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            openUserLink(navigationAction)
            return nil
        }

        #if os(iOS)
        @available(iOS 18.4, *)
        #endif
        func webView(
            _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
            initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
        ) {
            completionHandler(nil)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            expectsBlankNavigation = false
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === documentNavigation else { return }
            webView.evaluateJavaScript(
                "globalThis.openInboxReportHeight?.()", in: nil, in: Self.layoutWorld, completionHandler: nil
            )
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if navigation === documentNavigation { unavailable?.wrappedValue = true }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if navigation === documentNavigation { unavailable?.wrappedValue = true }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            unavailable?.wrappedValue = true
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == Self.heightHandler, message.frameInfo.isMainFrame,
                  let result = message.body as? [String: Any], result["id"] as? String == documentID,
                  let reported = result["height"] as? Double, reported.isFinite, reported >= 0 else { return }
            let measured = min(Self.maximumHeight, max(24, CGFloat(reported.rounded(.up))))
            if height?.wrappedValue != measured { height?.wrappedValue = measured }
            #if os(iOS)
            if let view = message.webView, let width = result["width"] as? Double {
                view.scrollView.isScrollEnabled = width > Double(view.bounds.width + 1) ||
                    reported > Double(Self.maximumHeight)
            }
            #endif
        }

        private func openUserLink(_ action: WKNavigationAction) {
            guard action.navigationType == .linkActivated, action.sourceFrame.isMainFrame,
                  let url = action.request.url, MailHTML.isUserLink(url) else { return }
            #if os(iOS)
            UIApplication.shared.open(url)
            #else
            NSWorkspace.shared.open(url)
            #endif
        }

        private static func document(
            _ html: String, allowRemoteImages: Bool, prefersDark: Bool,
            earlierSenders: [String], bodyFontSize: Double, id: String
        ) -> String {
            let imageSources = allowRemoteImages ? "data: https:" : "data:"
            let senderHints = (try? JSONEncoder().encode(earlierSenders))?.base64EncodedString() ?? ""
            return """
                <!doctype html>
                <html><head>
                <meta charset="utf-8">
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; \
                style-src 'unsafe-inline'; img-src \(imageSources); script-src 'none'; \
                connect-src 'none'; font-src 'none'; object-src 'none'; frame-src 'none'; child-src 'none'; \
                form-action 'none'; base-uri 'none'; media-src 'none'; worker-src 'none'; manifest-src 'none'">
                <meta name="referrer" content="no-referrer">
                <meta http-equiv="x-dns-prefetch-control" content="off">
                <meta name="open-inbox-document" content="\(id)">
                <meta name="open-inbox-dark" content="\(prefersDark ? "yes" : "no")">
                <meta name="open-inbox-earlier-senders" content="\(senderHints)">
                <meta name="viewport" content="width=device-width, initial-scale=1">
                <style>
                :where(html) { margin: 0; overflow-x: auto; overflow-y: hidden; color: #242A32; background: #fff; }
                :where(body) { display: flow-root; margin: 0; font: \(bodyFontSize)px/1.5 -apple-system, sans-serif; overflow-wrap: anywhere; }
                :where(img, svg, table) { max-width: 100%; }
                :where(pre) { white-space: pre-wrap; }
                :where(blockquote) { margin-inline: 0; padding-inline-start: 12px; border-inline-start: 1px solid #B5BFCA; }
                html[data-open-inbox-surface="dark"] {
                    color-scheme: dark;
                    --open-inbox-text: #E4E8EE;
                    --open-inbox-muted: #AAB3C0;
                    --open-inbox-link: #84C6FF;
                    color: var(--open-inbox-text);
                    background-color: #191C21;
                }
                html[data-open-inbox-surface="dark"] :where(blockquote) { border-color: #4A515D; }
                details[data-open-inbox-quote] { margin-block: 9px; }
                details[data-open-inbox-quote] > summary {
                    display: grid;
                    place-items: center;
                    width: 30px;
                    height: 20px;
                    list-style: none;
                    border-radius: 5px;
                    cursor: pointer;
                    font: 600 15px/1 -apple-system, sans-serif;
                    color: var(--open-inbox-link, #0B59A8);
                    background: rgba(76, 128, 182, .14);
                }
                details[data-open-inbox-quote] > summary::-webkit-details-marker { display: none; }
                details[data-open-inbox-quote] > summary:hover { background: rgba(76, 128, 182, .23); }
                details[data-open-inbox-quote] > summary:focus-visible { outline: 2px solid currentColor; }
                details[data-open-inbox-quote][open] > summary { margin-bottom: 8px; }
                </style></head><body>
                \(html)
                </body></html>
                """
        }

        static let layoutScript = #"""
            (() => {
                const body = document.body;
                const root = document.documentElement;
                const id = document.querySelector('meta[name="open-inbox-document"]')?.content;
                if (!body || !id) return;
                let lastHeight = -1;
                let lastWidth = -1;
                let scheduled = false;

                const quote = '[data-open-inbox-quote]';
                const filler = node => node.nodeType === Node.COMMENT_NODE ||
                    (node.nodeType === Node.TEXT_NODE && !node.textContent.trim()) ||
                    (node instanceof Element && node.matches('br, hr, meta, link, style, script, template, [hidden]'));

                const hasMessageBefore = node => {
                    for (let branch = node; branch && branch !== body; branch = branch.parentNode) {
                        for (let previous = branch.previousSibling; previous; previous = previous.previousSibling) {
                            if (filler(previous)) continue;
                            const text = previous.nodeType === Node.TEXT_NODE ? previous.textContent : previous.innerText;
                            if (previous instanceof Element && !previous.getClientRects().length) continue;
                            if (text?.trim() && !/^On .+ (?:wrote|sent):$/is.test(text.trim())) return true;
                        }
                    }
                    return false;
                };

                const quoteDisclosure = () => {
                    const details = document.createElement('details');
                    details.setAttribute('data-open-inbox-quote', '');
                    const summary = document.createElement('summary');
                    summary.textContent = '•••';
                    const label = () => {
                        const text = details.open ? 'Hide quoted text' : 'Show quoted text';
                        summary.setAttribute('aria-label', text);
                        summary.title = text;
                    };
                    label();
                    details.append(summary);
                    details.addEventListener('toggle', () => {
                        label();
                        report();
                    });
                    return details;
                };

                const fold = nodes => {
                    const details = quoteDisclosure();
                    nodes[0].before(details);
                    details.append(...nodes);
                };

                const emailAddresses = value => Array.from(value.toLowerCase().matchAll(
                    /[a-z0-9.!#$%&'*+/=?^_\x60{|}~-]+@(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]*[a-z0-9])?/g
                ), match => match[0]);

                const earlierAddresses = () => {
                    try {
                        const hints = document.querySelector('meta[name="open-inbox-earlier-senders"]')?.content || '';
                        const decoded = new TextDecoder().decode(Uint8Array.from(atob(hints), character => character.charCodeAt(0)));
                        return new Set(JSON.parse(decoded).flatMap(emailAddresses));
                    } catch {
                        return new Set();
                    }
                };

                const headingText = node => node.innerText.replace(/\u00a0/g, ' ').trimStart();
                const startsFrom = /^\s*From\s*:/i;
                const historyWrapper = '.gmail_quote, blockquote[type="cite" i], .AppleMailQuote';

                const matchingOutlookHeader = (text, addressHint, knownAddresses) => {
                    // Search the beginning of the block so labels deep in another quote cannot validate the boundary.
                    const fields = Array.from(text.slice(0, 1800).matchAll(/^[ \t]*(From|Sent|Date|To|Cc|Bcc|Subject)[ \t]*:[ \t]*/gim))
                        .filter(field => !/^(?:cc|bcc)$/i.test(field[1]));
                    const order = fields.slice(0, 4).map(field => field[1].toLowerCase().replace(/^date$/, 'sent'));
                    if (fields[0]?.index !== 0 || order.join(',') !== 'from,sent,to,subject') return false;
                    const from = text.slice(fields[0][0].length, fields[1].index);
                    return [...emailAddresses(from), ...addressHint].some(address => knownAddresses.has(address));
                };

                const firstFieldMailto = (block, fromSeed) => {
                    // Never use To/Cc addresses to validate From when only linked labels are visible.
                    const fields = Array.from(block.querySelectorAll('b, strong, th, td, p, div, span'));
                    const next = fields.find(field => /^(?:Sent|Date)\s*:/i.test(headingText(field)));
                    if (!next && /^[ \t]*(?:Sent|Date|To|Cc|Bcc|Subject)\s*:/im.test(headingText(block))) return [];
                    const links = block.querySelectorAll('a[href^="mailto:" i]');
                    return Array.from(links).filter(link => {
                        if (!(fromSeed.compareDocumentPosition(link) & Node.DOCUMENT_POSITION_FOLLOWING)) return false;
                        return !next || Boolean(link.compareDocumentPosition(next) & Node.DOCUMENT_POSITION_FOLLOWING);
                    }).flatMap(link => {
                        const href = link.getAttribute('href').slice(7).split('?')[0];
                        try { return emailAddresses(decodeURIComponent(href)); }
                        catch { return []; }
                    });
                };

                const findOutlookBoundary = () => {
                    const knownAddresses = earlierAddresses();
                    if (!knownAddresses.size) return null;
                    const visited = new Set();
                    for (const seed of body.querySelectorAll('b, strong, span, p, div, tr, th, td, table, section')) {
                        if (seed.closest(historyWrapper) || !startsFrom.test(headingText(seed))) continue;
                        let candidate = seed.closest('p, div, table, tr, section');
                        for (let depth = 0; candidate && candidate !== body && depth < 6; depth++) {
                            if (!visited.has(candidate)) {
                                visited.add(candidate);
                                const text = headingText(candidate);
                                if (!startsFrom.test(text)) break;
                                if (hasMessageBefore(candidate)) {
                                    if (matchingOutlookHeader(text, firstFieldMailto(candidate, seed), knownAddresses)) return candidate;

                                    // Some Outlook bodies use four adjacent block lines instead of a header container.
                                    const rows = [candidate];
                                    for (let next = candidate.nextElementSibling;
                                         next && rows.length < 7 && /^(?:Sent|Date|To|Cc|Bcc|Subject)\s*:/i.test(headingText(next));
                                         next = next.nextElementSibling) {
                                        rows.push(next);
                                    }
                                    if (rows.length > 1 && matchingOutlookHeader(
                                        rows.map(headingText).join('\n'), firstFieldMailto(candidate, seed), knownAddresses
                                    )) return candidate;
                                }
                            }
                            candidate = candidate.parentElement;
                        }
                    }
                    return null;
                };

                const foldOutlookSuffix = () => {
                    const boundary = findOutlookBoundary();
                    if (!boundary || !hasMessageBefore(boundary)) return;
                    let previous = boundary.previousSibling;
                    while (previous && !(previous instanceof HTMLHRElement) && filler(previous)) previous = previous.previousSibling;
                    const start = previous instanceof HTMLHRElement ? previous : boundary;
                    const range = document.createRange();
                    range.setStartBefore(start);
                    range.setEnd(body, body.childNodes.length);
                    const details = quoteDisclosure();
                    details.append(range.extractContents());
                    range.insertNode(details);
                };

                const foldHistory = () => {
                    foldOutlookSuffix();
                    for (const wrapper of body.querySelectorAll(historyWrapper)) {
                        if (!wrapper.closest(quote) && hasMessageBefore(wrapper)) fold([wrapper]);
                    }

                    for (const marker of body.querySelectorAll('[id="divRplyFwdMsg" i], .OutlookMessageHeader')) {
                        if (marker.closest(quote) || !hasMessageBefore(marker)) continue;
                        const headers = new Set((marker.textContent.match(/\b(?:from|sent|to|subject)\s*:/gi) || [])
                            .map(label => label.replace(/\s/g, '').toLowerCase()));
                        if (headers.size < 3 && marker.querySelectorAll('b, strong').length < 3) continue;

                        const wrapper = marker.parentElement;
                        const siblings = Array.from(wrapper.childNodes);
                        const start = siblings.indexOf(marker);
                        const before = siblings.slice(0, start);
                        const tail = siblings.slice(start + 1);
                        const content = tail.filter(node => !filler(node));
                        if (content.length === 0) continue;

                        // A dedicated wrapper or a single bounded message after the Outlook header.
                        if (wrapper !== body && wrapper.matches('div, section') && before.every(filler) && hasMessageBefore(wrapper)) {
                            fold([wrapper]);
                        } else if (content.length === 1 && content[0] instanceof Element &&
                                   content[0].matches('div, section, blockquote')) {
                            fold(siblings.slice(start));
                        }
                    }
                };

                const isDesignedMail = () => {
                    const tables = Array.from(body.querySelectorAll('table')).filter(table => !table.closest(quote));
                    if (tables.length >= 3) return true;
                    if (tables.some(table => table.querySelector('table') ||
                        Number.parseFloat(table.getAttribute('width')) >= 420 ||
                        Number.parseFloat(table.style.width) >= 420)) return true;
                    return Array.from(body.querySelectorAll('img[width], img[style]')).some(image => !image.closest(quote) &&
                        (Number.parseFloat(image.getAttribute('width')) >= 400 || Number.parseFloat(image.style.width) >= 400));
                };

                const rgb = value => {
                    if (!value.startsWith('rgb')) return null;
                    const components = value.match(/[\d.]+/g)?.map(Number);
                    return components?.length >= 3 ? components : null;
                };
                const neutral = color => Math.max(...color.slice(0, 3)) - Math.min(...color.slice(0, 3)) < 22;
                const luminance = color => color.slice(0, 3).reduce((sum, value, index) => {
                    const normalized = value / 255;
                    const linear = normalized <= 0.04045 ? normalized / 12.92 : ((normalized + 0.055) / 1.055) ** 2.4;
                    return sum + linear * [0.2126, 0.7152, 0.0722][index];
                }, 0);

                const darkenCorrespondence = () => {
                    if (document.querySelector('meta[name="open-inbox-dark"]')?.content !== 'yes' || isDesignedMail()) return;
                    const nodes = [root, body, ...Array.from(body.querySelectorAll('*')).slice(0, 4000)];
                    const retainedBackgrounds = new WeakMap();
                    const updates = [];
                    const canvasLuminance = luminance([25, 28, 33]);
                    for (const element of nodes) {
                        if (!(element instanceof HTMLElement)) continue;
                        const style = getComputedStyle(element);
                        const background = rgb(style.backgroundColor);
                        const paintsBackground = background && (background[3] ?? 1) > 0.1;
                        const lightBackground = paintsBackground && neutral(background) && Math.min(...background.slice(0, 3)) >= 224;
                        const retained = style.backgroundImage !== 'none' || (paintsBackground && !lightBackground) ||
                            retainedBackgrounds.get(element.parentElement) === true;
                        retainedBackgrounds.set(element, retained);
                        if (retained) continue;

                        const color = rgb(style.color);
                        let text;
                        if (color && element.closest('a[href]') && (luminance(color) + 0.05) / (canvasLuminance + 0.05) < 4.5) {
                            text = 'var(--open-inbox-link)';
                        } else if (color && neutral(color) && Math.max(...color.slice(0, 3)) <= 128) {
                            text = Math.max(...color.slice(0, 3)) <= 64 ? 'var(--open-inbox-text)' : 'var(--open-inbox-muted)';
                        }
                        if (lightBackground || text) updates.push([element, lightBackground, text]);
                    }
                    root.setAttribute('data-open-inbox-surface', 'dark');
                    for (const [element, lightBackground, text] of updates) {
                        if (lightBackground) {
                            element.style.setProperty('background-color', element === root ? '#191C21' : 'transparent', 'important');
                        }
                        if (text) element.style.setProperty('color', text, 'important');
                    }
                };

                const report = () => {
                    scheduled = false;
                    const bounds = body.getBoundingClientRect();
                    const range = document.createRange();
                    range.selectNodeContents(body);
                    const rangeBottom = range.getBoundingClientRect().bottom;
                    const bottomMargin = Number.parseFloat(getComputedStyle(body).marginBottom) || 0;
                    const scrollbar = Math.max(0, innerHeight - root.clientHeight);
                    const height = Math.ceil(Math.max(body.scrollHeight + Math.max(0, bounds.top),
                        bounds.bottom, rangeBottom) + Math.max(0, bottomMargin) + scrollbar);
                    const width = root.scrollWidth;
                    if (Number.isFinite(height) && (lastHeight !== height || lastWidth !== width)) {
                        lastHeight = height;
                        lastWidth = width;
                        window.webkit.messageHandlers.openInboxMeasure.postMessage({ id, height, width });
                    }
                };
                const schedule = () => {
                    if (scheduled) return;
                    scheduled = true;
                    requestAnimationFrame(report);
                };

                foldHistory();
                for (const field of document.querySelectorAll('input[type="file" i]')) field.disabled = true;
                darkenCorrespondence();
                globalThis.openInboxReportHeight = report;
                new ResizeObserver(schedule).observe(body);
                window.addEventListener('resize', schedule);
                document.addEventListener('load', schedule, true);
                document.addEventListener('error', schedule, true);
                report();
            })();
            """#
    }
}

#if os(iOS)
extension HTMLWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> MessageWebView { makeWebView(coordinator: context.coordinator) }
    func updateUIView(_ view: MessageWebView, context: Context) { updateWebView(view, coordinator: context.coordinator) }
    static func dismantleUIView(_ view: MessageWebView, coordinator: Coordinator) {
        dismantleWebView(view, coordinator: coordinator)
    }
}

private final class MessageWebView: WKWebView {}
#else
extension HTMLWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> MessageWebView { makeWebView(coordinator: context.coordinator) }
    func updateNSView(_ view: MessageWebView, context: Context) { updateWebView(view, coordinator: context.coordinator) }
    static func dismantleNSView(_ view: MessageWebView, coordinator: Coordinator) {
        dismantleWebView(view, coordinator: coordinator)
    }
}

private final class MessageWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) <= abs(event.scrollingDeltaY), let outerScrollView = enclosingScrollView {
            outerScrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}
#endif

@MainActor
private enum MessageResourcePolicy {
    private static let embeddedOnly = Task { await compile(allowRemoteImages: false) }
    private static let remoteImages = Task { await compile(allowRemoteImages: true) }

    static func rules(allowRemoteImages: Bool) async -> WKContentRuleList? {
        await (allowRemoteImages ? remoteImages : embeddedOnly).value
    }

    private static func compile(allowRemoteImages: Bool) async -> WKContentRuleList? {
        let blocked = #"{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}"#
        let allowed = #"{"trigger":{"url-filter":"^https://","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}"#
        let noCookies = #"{"trigger":{"url-filter":"^https://"},"action":{"type":"block-cookies"}}"#
        let rules = "[" + (allowRemoteImages ? [blocked, allowed, noCookies] : [blocked]).joined(separator: ",") + "]"
        let id = allowRemoteImages ? "open-inbox-https-images-v1" : "open-inbox-embedded-images-v1"
        guard let store = WKContentRuleListStore.default() else { return nil }
        return try? await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: rules)
    }
}
