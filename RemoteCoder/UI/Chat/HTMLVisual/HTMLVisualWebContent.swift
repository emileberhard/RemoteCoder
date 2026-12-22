import CoreFoundation
import Foundation
import WebKit

enum HTMLVisualEvent {
    case layout(height: Double)
    case interaction(active: Bool)
    case typing(active: Bool)
    case settled
}

enum HTMLVisualOpenRequest {
    case link(URL)
    case embedded(EmbeddedFileRequest, frame: CGRect)
}

struct VisualCommand: Sendable {
    let argv: [String]
    let cwd: String?
    let timeout: Duration?
}

struct VisualCommandResult: Sendable {
    let exitCode: Int
    let stdout: String
    let stderr: String
}

enum VisualPageReport: Sendable {
    case error(String)
    case pin(label: String, selector: String)
    case unpin(Int)
}

struct VisualPageChannel {
    let send: @MainActor (String) async throws -> Void
    let load: @MainActor () async throws -> String?
    let save: @MainActor (String) -> Task<Void, any Error>
    let run: @MainActor (VisualCommand) async throws -> VisualCommandResult
    let commands: VisualLiveCommands
    let report: @MainActor (VisualPageReport) -> Void

    struct Unavailable: LocalizedError {
        var errorDescription: String? { "Visual page API is unavailable here." }
    }
}

@MainActor
final class VisualLiveCommands {
    private let open: @MainActor (VisualCommand) throws -> LiveCommand
    private var running: [Int: LiveCommand] = [:]

    init(open: @escaping @MainActor (VisualCommand) throws -> LiveCommand) { self.open = open }

    var count: Int { running.count }

    var isPaused = false {
        didSet { if isPaused { stopAll() } }
    }

    func start(_ id: Int, _ command: VisualCommand) throws {
        guard !isPaused else { return }
        guard running[id] == nil else { throw CancellationError() }
        running[id] = try open(command)
    }

    func next(_ id: Int) async throws -> LiveCommandEvent {
        guard let command = running[id] else { throw CancellationError() }
        return try await command.next()
    }

    func stop(_ id: Int) {
        guard let command = running.removeValue(forKey: id) else { return }
        Task { await command.stop() }
    }

    func stopAll() {
        for id in running.keys { stop(id) }
    }
}

@MainActor
final class HTMLVisualWebContent {
    private let websiteDataStore = WKWebsiteDataStore.nonPersistent()

    func make(reference: HTMLVisualReference, theme: HTMLVisualTheme, resources: VisualDocument? = nil, channel: VisualPageChannel?, dialogs: HostHTMLDialogs? = nil,
              requestMicrophone: @escaping @MainActor () async -> Bool = { false },
              onEvent: @escaping @MainActor (HTMLVisualEvent) -> Void,
              open: @escaping @MainActor (HTMLVisualOpenRequest) -> Void,
              onRegistration: (WKUserContentController) -> Void = { _ in }) async throws -> WebPage {
        #if RC_PERF_HARNESS
        if AppStorageScope.isOfflineReplay {
            PerformanceReplayHTTP.blockVisual()
            throw PerformanceReplayScenario.Failure.invalidScenario("HTML visuals are outside the offline text replay")
        }
        #endif
        let origin = try Self.baseURL(for: reference)
        var configuration = WebPage.Configuration()
        configuration.websiteDataStore = websiteDataStore
        guard let scheme = URLScheme("rcapp") else { throw URLError(.unsupportedURL) }
        configuration.urlSchemeHandlers[scheme] = VisualResources(origin: origin, document: resources)
        if dialogs == nil {
            configuration.deviceSensorAuthorization = .init(decision: .deny)
        } else {
            configuration.deviceSensorAuthorization = .init { permission, frame, requester in
                await Self.sensorDecision(permission, isMainFrame: frame.isMainFrame, frameOrigin: frame.securityOrigin,
                    requester: requester, origin: origin, requestMicrophone: requestMicrophone)
            }
        }
        #if os(iOS)
        configuration.mediaPlaybackBehavior = .allowsInlinePlayback
        configuration.ignoresViewportScaleLimits = true
        #endif
        let controller = configuration.userContentController
        let bridge = HTMLVisualBridge(origin: origin, onEvent: onEvent, open: open, channel: channel)
        controller.addScriptMessageHandler(bridge, contentWorld: .defaultClient, name: "rcVisual")
        onRegistration(controller)
        do {
            let themeScript = try await Self.prepareThemeScript(theme)
            try Task.checkCancellation()
            controller.addUserScript(WKUserScript(source: themeScript,
                injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
            controller.addUserScript(WKUserScript(source: Self.channelScript,
                injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
            controller.addUserScript(WKUserScript(source: Self.pageScript,
                injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
            controller.addUserScript(WKUserScript(source: Self.layoutScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            #if os(iOS)
            controller.addUserScript(WKUserScript(source: Self.focusZoomScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            #endif
            let presenter = dialogs ?? HostHTMLDialogs(allowsPresentation: false)
            return WebPage(configuration: configuration, navigationDecider: HTMLVisualNavigation(origin: origin),
                           dialogPresenter: presenter)
        } catch {
            controller.removeScriptMessageHandler(forName: "rcVisual", contentWorld: .defaultClient)
            throw error
        }
    }

    static func sensorDecision(_ permission: WebPage.DeviceSensorAuthorization.Permission, isMainFrame: Bool,
                               frameOrigin: WKSecurityOrigin, requester: WKSecurityOrigin, origin: URL,
                               requestMicrophone: @MainActor () async -> Bool) async -> WKPermissionDecision {
        guard case .mediaCapture(.microphone) = permission else { return .prompt }
        func matches(_ candidate: WKSecurityOrigin) -> Bool {
            candidate.protocol == origin.scheme && candidate.host == origin.host && candidate.port == (origin.port ?? 0)
        }
        guard isMainFrame, matches(requester), matches(frameOrigin) else { return .deny }
        return await requestMicrophone() ? .grant : .deny
    }

    func discardStorage() async {
        await websiteDataStore.removeData(ofTypes: Self.storageTypes, modifiedSince: .distantPast)
    }

    private static let storageTypes: Set<String> = [WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage,
        WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeFileSystem,
        WKWebsiteDataTypeCookies]

    static func baseURL(for reference: HTMLVisualReference) throws -> URL {
        guard let url = URL(string: "rcapp://\(reference.digest).rc-visual.invalid/") else { throw URLError(.badURL) }
        return url
    }

    @concurrent
    private static func prepareThemeScript(_ theme: HTMLVisualTheme) async throws -> String {
        let values = try JSONSerialization.data(withJSONObject: theme.variables, options: [.sortedKeys])
        guard let serialized = String(data: values, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        return """
            (() => {
                const variables = \(serialized);
                const install = () => {
                    for (const [name,value] of Object.entries(variables)) document.documentElement.style.setProperty(name,value);
                };
                if (document.documentElement) install();
                else new MutationObserver((_,observer) => { if (document.documentElement) { install(); observer.disconnect(); } }).observe(document,{childList:true,subtree:true});
            })();
            """
    }

    @concurrent
    private static func prepareData(_ html: String) async -> Data {
        Data((documentPrefix + html + "</html>").utf8)
    }

    nonisolated private static let documentPrefix = """
        <!doctype html><html><head><meta charset="utf-8">\
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">\
        <style>\(HTMLVisualTheme.baseCSS.replacing("\n", with: " "))\(probeCSS)</style></head>
        """

    #if DEBUG
    nonisolated private static let probeCSS = ProcessInfo.processInfo.arguments.contains("-html-visual-fixture-probe")
        ? "html{background:#00ffff !important}" : ""
    #else
    nonisolated private static let probeCSS = ""
    #endif

    static func load(_ page: WebPage, html: String, reference: HTMLVisualReference) async throws {
        let origin = try baseURL(for: reference)
        guard let response = HTTPURLResponse(url: origin, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": contentSecurityPolicy]
        ) else { throw URLError(.badServerResponse) }
        let data = await prepareData(html)
        try Task.checkCancellation()
        for try await event in page.load(simulatedRequest: URLRequest(url: origin), response: response, responseData: data)
            where event == .committed { break }
        try Task.checkCancellation()
        try await page.callJavaScript("""
            if (document.readyState !== 'complete') await Promise.race([
                new Promise(resolve => addEventListener('load', resolve, {once: true})),
                new Promise(resolve => setTimeout(resolve, 500))]);
            globalThis.rcVisualRevealed = true;
            globalThis.rcVisualMeasure?.(true);
            """, contentWorld: .defaultClient)
    }

    static func apply(_ page: WebPage, theme: HTMLVisualTheme, viewerMargin: Double?) async throws {
        let variables = await prepareVariables(theme)
        try Task.checkCancellation()
        try await page.callJavaScript("""
            const root = document.documentElement.style;
            for (const [name,value] of Object.entries(variables)) root.setProperty(name,value);
            root.setProperty('overflow',margin === null ? 'clip' : 'clip auto','important');
            if (margin === null) window.scrollTo(0,0);
            else {
                root.setProperty('padding-inline',margin + 'px','important');
                const lock = () => {
                    const zoomed = visualViewport.scale > 1.01;
                    root.setProperty('touch-action',zoomed ? 'auto' : 'pan-y pinch-zoom','important');
                    if (!zoomed && scrollX !== 0) window.scrollTo({left: 0, top: scrollY, behavior: 'instant'});
                };
                if (!globalThis.rcVisualViewerLock) {
                    globalThis.rcVisualViewerLock = true;
                    visualViewport.addEventListener('resize', lock);
                }
                lock();
            }
            globalThis.rcVisualMeasure?.(true);
            """, arguments: ["variables": variables, "margin": viewerMargin.map { $0 as Any } ?? NSNull()], contentWorld: .defaultClient)
    }

    static func setBottomInset(_ inset: Double, on page: WebPage) async {
        _ = try? await page.callJavaScript("""
            document.documentElement.style.setProperty('padding-bottom',inset + 'px','important');
            """, arguments: ["inset": inset], contentWorld: .defaultClient)
    }

    static func deliverState(json: String?, to page: WebPage) async {
        _ = try? await page.callJavaScript("globalThis.rcDeliverState?.(json)",
            arguments: ["json": json as Any? ?? NSNull()], contentWorld: .page)
    }

    static func setPointing(_ pointing: Bool, pins: [[String: String]], on page: WebPage) async {
        _ = try? await page.callJavaScript("globalThis.rcPoint?.(pointing,pins)",
            arguments: ["pointing": pointing, "pins": pins], contentWorld: .page)
    }

    static func scrollOffset(of page: WebPage) async -> CGPoint? {
        guard let offset = try? await page.callJavaScript("return [scrollX, scrollY]", contentWorld: .defaultClient)
            as? [Double], offset.count == 2 else { return nil }
        return CGPoint(x: offset[0], y: offset[1])
    }

    static func scroll(_ page: WebPage, to offset: CGPoint) async {
        _ = try? await page.callJavaScript("""
            const go = () => scrollTo({left: x, top: y, behavior: 'instant'});
            const there = () => Math.abs(scrollX - x) <= 1 && Math.abs(scrollY - y) <= 1;
            go();
            if (there()) return;
            const gestures = ['pointerdown','touchstart','wheel','keydown'];
            const stop = () => {
                observer.disconnect();
                clearTimeout(timer);
                for (const gesture of gestures) removeEventListener(gesture, stop, true);
            };
            const observer = new ResizeObserver(() => { go(); if (there()) stop(); });
            const timer = setTimeout(stop, 2000);
            for (const gesture of gestures) addEventListener(gesture, stop, true);
            observer.observe(document.documentElement);
            """, arguments: ["x": offset.x, "y": offset.y], contentWorld: .defaultClient)
    }

    static func awaitPaint(_ page: WebPage) async throws {
        try await page.callJavaScript("""
            await new Promise(resolve => {
                requestAnimationFrame(() => requestAnimationFrame(resolve));
                setTimeout(resolve, 250);
            });
            """, contentWorld: .defaultClient)
    }

    @concurrent
    private static func prepareVariables(_ theme: HTMLVisualTheme) async -> [String: String] {
        theme.variables
    }

    private static let contentSecurityPolicy = "sandbox allow-scripts allow-same-origin allow-forms allow-modals allow-pointer-lock; default-src 'self' * wss: data: blob: 'unsafe-inline' 'unsafe-eval'; object-src 'none'; base-uri 'none'; form-action 'none'"

    private static let channelScript = """
        (() => {
            let gesture = -Infinity, sending = false;
            const activates = {pointerdown: event => event.pointerType === 'mouse', click: () => true,
                               keydown: event => event.key !== 'Escape'};
            for (const [type,counts] of Object.entries(activates))
                addEventListener(type,event => { if (event.isTrusted && counts(event)) gesture = performance.now(); },true);

            const pageKinds = new Set(['send','load','save','run','start','read','stop','error','pin','unpin']);
            document.addEventListener('rcvisualrequest', async event => {
                let request;
                try { request = JSON.parse(event.detail); } catch { return; }
                const id = request?.id;
                if (!Number.isSafeInteger(id)) return;
                const finish = (value,error) => document.dispatchEvent(new CustomEvent('rcvisualresult',
                    {detail:JSON.stringify({id,value,error})}));
                if (!pageKinds.has(request.kind)) return finish(null,'Unauthorized visual message.');
                const isSend = request.kind === 'send';
                if (isSend) {
                    if (performance.now() - gesture > 5000) return finish(null,'Sending needs a tap.');
                    if (sending) return finish(null,'This visual is still sending a message.');
                    gesture = -Infinity;
                    sending = true;
                }
                delete request.id;
                try { finish(await window.webkit.messageHandlers.rcVisual.postMessage(request),null); }
                catch (error) { finish(null,String(error?.message ?? error)); }
                finally { if (isSend) sending = false; }
            });
        })();
        """

    private static let pageScript = """
        (() => {
            let sequence = 0, saveTimer, nextSave, lastPost = -Infinity, loading, pointing = false;
            const pending = new Map();
            const request = (kind, fields = {}) => new Promise((resolve,reject) => {
                const id = ++sequence;
                pending.set(id, {resolve,reject});
                document.dispatchEvent(new CustomEvent('rcvisualrequest',{detail:JSON.stringify({id,kind,...fields})}));
            });
            document.addEventListener('rcvisualresult',event => {
                let result;
                try { result = JSON.parse(event.detail); } catch { return; }
                const waiter = pending.get(result?.id);
                if (!waiter) return;
                pending.delete(result.id);
                if (result.error) waiter.reject(new Error(result.error)); else waiter.resolve(result.value);
            });
            const post = () => {
                clearTimeout(saveTimer);
                const save = nextSave;
                if (!save) return;
                nextSave = undefined;
                lastPost = performance.now();
                request('save', {json:save.json}).then(() => save.waiters.forEach(waiter => waiter.resolve()),
                    error => save.waiters.forEach(waiter => waiter.reject(error)));
            };
            const save = value => {
                let json;
                try { json = JSON.stringify(value); } catch (error) { return Promise.reject(error); }
                if (typeof json !== 'string') return Promise.reject(new TypeError('save requires a JSON value.'));
                if (new TextEncoder().encode(json).length > 262144) return Promise.reject(new Error('Visual state exceeds 256 KiB.'));
                return new Promise((resolve,reject) => {
                    if (!nextSave) nextSave = {json,waiters:[]};
                    nextSave.json = json;
                    nextSave.waiters.push({resolve,reject});
                    clearTimeout(saveTimer);
                    saveTimer = setTimeout(() => post(), Math.max(0, 50 - (performance.now() - lastPost)));
                });
            };
            let running = 0, commands = 0;
            const expected = new WeakSet();
            const live = async (argv, {cwd, timeoutMs, onText, onBytes, signal}) => {
                for (const callback of [onText, onBytes])
                    if (callback != null && typeof callback !== 'function') throw new TypeError('onText and onBytes must be functions.');
                if (onText && onBytes) throw new TypeError('run takes onText or onBytes, not both.');
                signal?.throwIfAborted();
                const id = ++commands;
                const collecting = !onText && !onBytes;
                const collected = {stdout:'',stderr:''};
                const room = {stdout:1048576,stderr:1048576};
                const decoders = {stdout:new TextDecoder(),stderr:new TextDecoder()};
                const deliver = onText ?? ((text,stream) => { collected[stream] += text; });
                const follow = async () => {
                    await request('start',{live:id,argv,cwd,timeoutMs:collecting ? Math.min(timeoutMs ?? 120000,120000) : timeoutMs});
                    for (;;) {
                        signal?.throwIfAborted();
                        const event = await request('read',{live:id});
                        signal?.throwIfAborted();
                        if (event.stopped) {
                            const left = new DOMException('The command stopped because this page left the screen.','AbortError');
                            expected.add(left);
                            throw left;
                        }
                        if (event.stream === undefined) {
                            if (!onBytes) for (const stream of ['stdout','stderr']) {
                                const rest = decoders[stream].decode();
                                if (rest) await deliver(rest,stream);
                            }
                            return {exitCode:event.exitCode,...collected};
                        }
                        let bytes = Uint8Array.fromBase64(event.data);
                        if (onBytes) { await onBytes(bytes,event.stream); continue; }
                        if (collecting) {
                            bytes = bytes.subarray(0,room[event.stream]);
                            room[event.stream] -= bytes.length;
                        }
                        const text = decoders[event.stream].decode(bytes,{stream:true});
                        if (text) await deliver(text,event.stream);
                    }
                };
                const aborted = Promise.withResolvers();
                const abort = () => {
                    if (signal.reason instanceof Object) expected.add(signal.reason);
                    aborted.reject(signal.reason);
                };
                signal?.addEventListener('abort',abort,{once:true});
                try { return await Promise.race([aborted.promise,follow()]); }
                finally {
                    signal?.removeEventListener('abort',abort);
                    request('stop',{live:id}).catch(() => {});
                }
            };
            Object.defineProperty(window,'remotecoder',{value:Object.freeze({
                async send(text) {
                    if (typeof text !== 'string' || !text.trim() || new TextEncoder().encode(text).length > 16384)
                        throw new TypeError('send requires non-empty text of at most 16 KiB.');
                    post();
                    await request('send',{text});
                },
                load: () => loading ??= request('load')
                    .then(json => json === null ? null : JSON.parse(json))
                    .finally(() => { loading = undefined; }),
                save,
                async run(argv, options = {}) {
                    if (running >= 4) throw new Error('This page already has four commands running.');
                    running++;
                    try {
                        const timeoutMs = options?.timeoutMs;
                        if (timeoutMs != null && !Number.isFinite(timeoutMs))
                            throw new TypeError('run timeoutMs must be a finite number.');
                        if (options?.onText != null || options?.onBytes != null || options?.signal != null)
                            return await live(argv,options);
                        return await request('run',{argv,cwd:options?.cwd,timeoutMs});
                    } finally { running--; }
                },
                live: true,
                sent: null
            })});
            globalThis.rcDeliverState = json => {
                dispatchEvent(new CustomEvent('remotecoderstate',{detail:json === null ? null : JSON.parse(json)}));
                document.dispatchEvent(new Event('rcvisualstateapplied'));
            };
            addEventListener('pagehide', () => post());
            document.addEventListener('visibilitychange', () => { if (document.hidden) post(); });
            const report = (op, fields) => request(op,fields).catch(() => {});
            const reported = new Set();
            const reportError = raw => {
                if (reported.size >= 5) return;
                const bytes = new Uint8Array(500);
                const {written} = new TextEncoder().encodeInto(String(raw).slice(0,500), bytes);
                const message = new TextDecoder().decode(bytes.subarray(0,written));
                if (reported.has(message)) return;
                reported.add(message);
                report('error',{message});
            };
            addEventListener('error', event => { if (event.message) reportError(event.message); });
            addEventListener('unhandledrejection', event => {
                if (expected.has(event.reason)) event.preventDefault();
                else reportError(event.reason);
            }, true);

            const selector = element => {
                const parts = [];
                for (let node = element; node && node !== document.documentElement; node = node.parentElement) {
                    const name = CSS.escape(node.localName);
                    if (node.id) { parts.unshift('#' + CSS.escape(node.id)); break; }
                    const siblings = [...(node.parentElement?.children ?? [])].filter(sibling => sibling.localName === node.localName);
                    parts.unshift(name + (siblings.length > 1 ? ':nth-of-type(' + (siblings.indexOf(node)+1) + ')' : ''));
                }
                return parts.join(' > ');
            };
            let layer, dim;
            const anchors = new Map();
            let pinIDs = new Set(), pendingAnchor;
            const placed = new WeakMap();
            globalThis.rcPoint = (enabled,pins) => {
                pointing = enabled;
                if (!layer) {
                    if (!pointing && !pins.length) return;
                    layer = document.createElement('div');
                    layer.style.cssText='position:absolute;inset:0;pointer-events:none;z-index:2147483647';
                    dim = document.createElement('div');
                    dim.style.cssText='position:fixed;inset:0;background:rgba(0,0,0,.08);pointer-events:none;z-index:2147483646';
                    document.body.append(dim,layer);
                }
                dim.hidden = !pointing;
                layer.replaceChildren();
                const visibleIDs = new Set(pins.map(pin => pin.id));
                for (const id of anchors.keys()) if (!visibleIDs.has(id)) anchors.delete(id);
                const added = pins.find(pin => !pinIDs.has(pin.id) && pin.selector === pendingAnchor?.selector);
                if (added) anchors.set(added.id,pendingAnchor.point);
                pendingAnchor = undefined;
                for (const [index,pin] of pins.entries()) {
                    let target;
                    try { target = document.querySelector(pin.selector); } catch { continue; }
                    if (!target) continue;
                    const rect = target.getBoundingClientRect();
                    const anchor = anchors.get(pin.id);
                    const x = rect.left + rect.width * (anchor?.x ?? 0.85);
                    const y = rect.top + rect.height * (anchor?.y ?? 0.15);
                    const marker = document.createElement('button');
                    marker.type = 'button';
                    marker.textContent = index + 1;
                    marker.setAttribute('aria-label','Pin '+(index+1)+', '+pin.label);
                    marker.style.cssText='position:absolute;pointer-events:auto;border:0;border-radius:50%;width:26px;height:26px;transform:translate(-50%,-50%);color:white;background:var(--rc-accent);padding:0';
                    marker.style.left = (x + scrollX) + 'px';
                    marker.style.top = (y + scrollY) + 'px';
                    placed.set(marker,index+1);
                    layer.append(marker);
                    if (!pinIDs.has(pin.id) && !matchMedia('(prefers-reduced-motion: reduce)').matches)
                        marker.animate([{scale:0.7,opacity:0},{scale:1,opacity:1}],{duration:160});
                }
                pinIDs = visibleIDs;
            };
            addEventListener('click', event => {
                if (!event.isTrusted || !(event.target instanceof Element)) return;
                const n = placed.get(event.target);
                if (!pointing && !n) return;
                event.preventDefault();
                event.stopImmediatePropagation();
                if (n) { report('unpin',{n}); return; }
                const element = event.target;
                const path = selector(element);
                if (!path) return;
                const label = element.closest('[data-rc-label]')?.getAttribute('data-rc-label')
                    || element.closest('[aria-label]')?.getAttribute('aria-label') || element.textContent.trim() || element.localName;
                const rect = element.getBoundingClientRect();
                pendingAnchor = rect.width && rect.height ? {selector:path,point:{
                    x:(event.clientX-rect.left)/rect.width,y:(event.clientY-rect.top)/rect.height}} : undefined;
                report('pin',{label:[...label].slice(0,80).join(''),selector:path});
            },true);
        })();
        """

    #if os(iOS)
    private static let focusZoomScript = """
        for (const meta of document.querySelectorAll('meta[name="viewport" i]')) {
            const entries = meta.content.split(/[,;]/).map(entry => entry.trim())
                .filter(entry => entry && !/^maximum-scale\\s*=/i.test(entry));
            meta.content = [...entries,'maximum-scale=1'].join(',');
        }
        """
    #endif

    private static let layoutScript = """
        (() => {
            const send = value => window.webkit.messageHandlers.rcVisual.postMessage(value);
            let height = -1, scheduled = false, focused = false, selected = false;
            const pointers = new Set();
            let interacting = false, typing = false;
            const textless = new Set(['button','checkbox','color','file','hidden','image','radio','range','reset','submit']);
            const takesText = element => element instanceof HTMLTextAreaElement
                || element instanceof HTMLInputElement && !textless.has(element.type)
                || element instanceof HTMLElement && element.isContentEditable;
            const type = active => { if (active !== typing) { typing = active; send({kind:'typing',active}); } };
            const interaction = () => {
                const active = focused || selected || pointers.size > 0;
                if (active !== interacting) { interacting = active; send({kind:'interaction',active}); }
            };
            const measure = (force = false) => {
                scheduled = false;
                const measured = Math.min(20000,Math.ceil(Math.max(0,document.documentElement.getBoundingClientRect().height)));
                if (Number.isFinite(measured) && (force || measured !== height)) { height = measured; send({kind:'layout',height}); }
            };
            globalThis.rcVisualMeasure = measure;
            const schedule = () => { if (!scheduled) { scheduled = true; queueMicrotask(() => measure()); } };
            new ResizeObserver(schedule).observe(document.documentElement,{box:'border-box'});
            let settleTimer;
            const settle = () => {
                if (!globalThis.rcVisualRevealed) return;
                clearTimeout(settleTimer); settleTimer = setTimeout(() => send({kind:'settled'}),1000);
            };
            if (document.body) new MutationObserver(settle).observe(document.body,{childList:true,subtree:true,characterData:true,attributes:true});
            document.addEventListener('load',settle,true);
            window.addEventListener('load',settle);
            document.fonts.addEventListener('loadingdone',settle);
            document.addEventListener('focusin', event => { focused = true; type(takesText(event.target)); interaction(); },true);
            document.addEventListener('focusout', () => queueMicrotask(() => {
                focused = document.activeElement !== document.body && document.activeElement !== document.documentElement;
                type(focused && takesText(document.activeElement));
                interaction();
            }),true);
            document.addEventListener('pointerdown', event => { if (event.isTrusted && pointers.size < 16) { pointers.add(event.pointerId); interaction(); } },true);
            const release = event => { pointers.delete(event.pointerId); interaction(); };
            document.addEventListener('pointerup',release,true);
            document.addEventListener('pointercancel',release,true);
            document.addEventListener('selectionchange',() => { selected = document.getSelection()?.isCollapsed === false; interaction(); });
            window.addEventListener('blur',() => { focused = false; selected = false; pointers.clear(); type(false); interaction(); });
            document.addEventListener('input',settle,true);
            document.addEventListener('change',settle,true);
            document.addEventListener('rcvisualstateapplied',settle);
            let latestOpen = 0, reading;
            const embed = async (source,name,element) => {
                const request = ++latestOpen;
                reading?.abort();
                const controller = reading = new AbortController();
                const rect = element.getBoundingClientRect();
                const response = await fetch(source,{signal:controller.signal});
                if (Number(response.headers.get('content-length')) > \(EmbeddedFile.maximumBytes)) { controller.abort(); return; }
                const blob = await response.blob();
                if (request !== latestOpen || blob.size > \(EmbeddedFile.maximumBytes)) return;
                const url = await new Promise((resolve,reject) => {
                    const reader = new FileReader();
                    reader.onload = () => resolve(reader.result);
                    reader.onerror = () => reject(reader.error);
                    reader.readAsDataURL(blob);
                });
                if (request !== latestOpen || typeof url !== 'string' || url.length > \(EmbeddedFile.maximumDataURLLength)) return;
                send({kind:'open',url,name:name.slice(0,200),frame:[rect.left,rect.top,rect.width,rect.height]});
            };
            globalThis.rcVisualEmbed = embed;
            document.addEventListener('click',event => {
                const link = event.composedPath().find(node => node instanceof Element && node.matches('a[href],area[href]'));
                if (!link) return;
                let destination;
                try { destination = new URL(link.getAttribute('href'),document.baseURI); } catch { event.preventDefault(); return; }
                const localAnchor = destination.origin === location.origin && destination.pathname === location.pathname && destination.search === location.search && destination.hash;
                if (localAnchor) return;
                event.preventDefault();
                if (!event.isTrusted) return;
                if (['data:','blob:'].includes(destination.protocol) || destination.protocol===location.protocol && destination.host===location.host) {
                    embed(destination.href,link.getAttribute('download') || '',link).catch(() => {});
                } else if (destination.protocol !== 'javascript:' && destination.href.length <= 4096) {
                    send({kind:'link',url:destination.href});
                }
            },true);
            const interactive = 'a[href],area[href],button,label,summary,select,input,textarea,[role=button],[role=link],[onclick],[contenteditable]:not([contenteditable=false])';
            window.addEventListener('click',event => {
                if (!event.isTrusted || event.defaultPrevented) return;
                const path = event.composedPath();
                const index = path.findIndex(node => node instanceof HTMLImageElement || node instanceof HTMLVideoElement && !node.controls);
                if (index < 0 || path.slice(index).some(node => node instanceof Element && node.matches(interactive))) return;
                const media = path[index];
                const source = media.currentSrc || media.src;
                if (!/^(data|blob):/i.test(source) && !source.startsWith(location.protocol+"//"+location.host+"/")) return;
                embed(source,media.getAttribute('alt') || media.getAttribute('title') || '',media).catch(() => {});
            });
        })();
        """
}

@MainActor
private final class HTMLVisualBridge: NSObject, WKScriptMessageHandlerWithReply {
    private let origin: URL
    private let onEvent: @MainActor (HTMLVisualEvent) -> Void
    private let open: @MainActor (HTMLVisualOpenRequest) -> Void
    private let channel: VisualPageChannel?
    private var running = 0
    private var lastInteraction = false

    init(origin: URL, onEvent: @escaping @MainActor (HTMLVisualEvent) -> Void,
         open: @escaping @MainActor (HTMLVisualOpenRequest) -> Void,
         channel: VisualPageChannel?) {
        self.origin = origin
        self.onEvent = onEvent
        self.open = open
        self.channel = channel
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, let url = message.frameInfo.request.url,
              url.host == origin.host, url.scheme == origin.scheme, url.port == origin.port,
              let value = message.body as? [String: Any], let op = value["kind"] as? String,
              let allowed = Self.keys[op], value.keys.allSatisfy(allowed.contains) else {
            return replyHandler(nil, "Unauthorized visual message.")
        }
        if ["layout", "interaction", "typing", "settled", "link", "open"].contains(op) {
            receive(op, value)
            return replyHandler(nil, nil)
        }
        guard let channel else {
            return replyHandler(nil, VisualPageChannel.Unavailable().localizedDescription)
        }
        switch op {
        case "error":
            if let message = value["message"] as? String {
                let bytes = message.utf8
                var end = bytes.index(bytes.startIndex, offsetBy: min(500, bytes.count))
                while end.samePosition(in: message.unicodeScalars) == nil { end = bytes.index(before: end) }
                channel.report(.error(String(decoding: bytes[..<end], as: UTF8.self)))
            }
            return replyHandler(nil, nil)
        case "pin":
            if let label = value["label"] as? String, let selector = value["selector"] as? String {
                channel.report(.pin(label: label, selector: selector))
            }
            return replyHandler(nil, nil)
        case "unpin":
            if let n = value["n"] as? Int { channel.report(.unpin(n)) }
            return replyHandler(nil, nil)
        default: break
        }
        if op == "save" {
            guard let json = value["json"] as? String else {
                return replyHandler(nil, "save requires a JSON value.")
            }
            guard json.utf8.count <= 256 * 1024 else {
                return replyHandler(nil, "Visual state exceeds 256 KiB.")
            }
            let saving = channel.save(json)
            Task {
                do {
                    try await saving.value
                    replyHandler(nil, nil)
                } catch {
                    replyHandler(nil, error.localizedDescription)
                }
            }
            return
        }
        if op == "run" || op == "start" {
            guard running + channel.commands.count < 4 else {
                return replyHandler(nil, "This page already has four commands running.")
            }
        }
        if ["start", "read", "stop"].contains(op) {
            guard let id = value["live"] as? Int else { return replyHandler(nil, "Unauthorized visual message.") }
            return receive(op, live: id, value, channel.commands, replyHandler)
        }
        if op == "run" { running += 1 }
        Task {
            defer { if op == "run" { running -= 1 } }
            do {
                switch op {
                case "send":
                    guard let text = value["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          text.utf8.count <= 16 * 1024 else {
                        return replyHandler(nil, "send requires non-empty text of at most 16 KiB.")
                    }
                    try await channel.send(text)
                    replyHandler(nil, nil)
                case "load":
                    replyHandler(try await channel.load() as Any? ?? NSNull(), nil)
                case "run":
                    let result = try await channel.run(Self.command(value))
                    replyHandler(["exitCode": result.exitCode, "stdout": result.stdout, "stderr": result.stderr], nil)
                default: throw VisualPageChannel.Unavailable()
                }
            } catch {
                replyHandler(nil, error.localizedDescription)
            }
        }
    }

    private func receive(_ op: String, live id: Int, _ value: [String: Any], _ commands: VisualLiveCommands,
                         _ replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        switch op {
        case "start":
            do {
                try commands.start(id, Self.command(value))
                replyHandler(nil, nil)
            } catch { replyHandler(nil, error.localizedDescription) }
        case "read":
            Task {
                do {
                    switch try await commands.next(id) {
                    case .output(let stream, let data):
                        replyHandler(["stream": stream.rawValue, "data": await Self.base64(data)], nil)
                    case .exit(let code): replyHandler(["exitCode": code], nil)
                    }
                } catch is CancellationError { replyHandler(["stopped": true], nil) }
                catch { replyHandler(nil, error.localizedDescription) }
            }
        default:
            commands.stop(id)
            replyHandler(nil, nil)
        }
    }

    @concurrent private static func base64(_ data: Data) async -> String { data.base64EncodedString() }

    private static func command(_ value: [String: Any]) throws -> VisualCommand {
        guard let argv = value["argv"] as? [String], let program = argv.first, !program.isEmpty else {
            throw LiveCommandFailure(errorDescription: "run requires an array of strings with a non-empty command.")
        }
        let cwd = value["cwd"] as? String
        if let raw = value["cwd"], !(raw is NSNull), cwd == nil {
            throw LiveCommandFailure(errorDescription: "run cwd must be a string.")
        }
        var timeout: Duration?
        if let raw = value["timeoutMs"], !(raw is NSNull) {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else {
                throw LiveCommandFailure(errorDescription: "run timeoutMs must be a finite number.")
            }
            timeout = .milliseconds(min(max(1, number.doubleValue), 1e12))
        }
        return VisualCommand(argv: argv, cwd: cwd, timeout: timeout)
    }

    private static let keys: [String: Set<String>] = [
        "layout": ["kind","height"], "interaction": ["kind","active"], "typing": ["kind","active"], "settled": ["kind"],
        "link": ["kind","url"], "open": ["kind","url","name","frame"],
        "send": ["kind","text"], "load": ["kind"], "save": ["kind","json"], "run": ["kind","argv","cwd","timeoutMs"],
        "start": ["kind","live","argv","cwd","timeoutMs"], "read": ["kind","live"], "stop": ["kind","live"],
        "error": ["kind","message"], "pin": ["kind","label","selector"], "unpin": ["kind","n"],
    ]

    private func receive(_ kind: String, _ value: [String: Any]) {
        switch kind {
        case "layout":
            guard let height = value["height"] as? Double, height.isFinite, height >= 0,
                  height <= 20_000, height.rounded() == height else { return }
            onEvent(.layout(height: height))
        case "interaction":
            guard let active = value["active"] as? Bool, active != lastInteraction else { return }
            lastInteraction = active
            onEvent(.interaction(active: active))
        case "typing":
            guard let active = value["active"] as? Bool else { return }
            onEvent(.typing(active: active))
        case "settled": onEvent(.settled)
        case "link":
            guard let raw = value["url"] as? String, raw.utf8.count <= 4096,
                  let url = URL(string: raw), url.host != origin.host else { return }
            open(.link(url))
        case "open":
            guard let raw = value["url"] as? NSString, raw.length <= EmbeddedFile.maximumDataURLLength,
                  raw.range(of: "data:", options: [.anchored, .caseInsensitive]).location != NSNotFound,
                  let name = value["name"] as? String, name.utf16.count <= 200,
                  let frame = value["frame"] as? [Double], frame.count == 4, frame.allSatisfy(\.isFinite),
                  frame[2] >= 0, frame[3] >= 0 else { return }
            open(.embedded(EmbeddedFileRequest(dataURL: raw as String, suggestedName: name),
                           frame: CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])))
        default: break
        }
    }
}

@MainActor
private final class HTMLVisualNavigation: WebPage.NavigationDeciding {
    private let origin: URL
    private var initialLoad = true

    init(origin: URL) { self.origin = origin }

    func decidePolicy(for action: WebPage.NavigationAction,
                      preferences: inout WebPage.NavigationPreferences) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let target = action.target else { return .cancel }
        if !target.isMainFrame { return .allow }
        if initialLoad, action.navigationType == .other, url == origin {
            initialLoad = false
            return .allow
        }
        if action.navigationType == .linkActivated, url.host == origin.host,
           url.scheme == origin.scheme, url.path == origin.path, url.query == nil, url.fragment != nil {
            return .allow
        }
        return .cancel
    }

    func decidePolicy(for response: WebPage.NavigationResponse) async -> WKNavigationResponsePolicy {
        response.canShowMimeType ? .allow : .cancel
    }
}

struct VisualResources: URLSchemeHandler {
    let origin: URL
    let document: VisualDocument?

    func reply(for request: URLRequest) -> some AsyncSequence<URLSchemeTaskResult, any Error> {
        let stream = VisualResource(origin: origin, document: document, request: request)
        return AsyncThrowingStream(unfolding: { try await stream.next() })
    }
}

private actor VisualResource {
    let origin: URL
    let document: VisualDocument?
    let request: URLRequest
    private var remaining: Range<Int>?

    init(origin: URL, document: VisualDocument?, request: URLRequest) {
        self.origin = origin
        self.document = document
        self.request = request
    }

    private func interval(_ value: String, size: Int) -> Range<Int>? {
        guard value.hasPrefix("bytes=") else { return nil }
        let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, size > 0 else { return nil }
        if parts[0].isEmpty {
            guard let count = Int(parts[1]), count > 0 else { return nil }
            return max(0, size - count)..<size
        }
        guard let start = Int(parts[0]), start >= 0, start < size else { return nil }
        if parts[1].isEmpty { return start..<size }
        guard let last = Int(parts[1]), last >= start else { return nil }
        return start..<(min(last, size - 1) + 1)
    }

    func next() async throws -> URLSchemeTaskResult? {
        try Task.checkCancellation()
        guard let url = request.url, url.scheme == origin.scheme, url.host == origin.host,
              url.port == origin.port, url.user == nil, url.password == nil, let document,
              let path = String(url.path(percentEncoded: true).dropFirst()).removingPercentEncoding,
              let asset = document.files[path], request.httpMethod == "GET" || request.httpMethod == "HEAD"
        else { throw URLError(.fileDoesNotExist) }
        let media = asset.mime.hasPrefix("video/") || asset.mime.hasPrefix("audio/")
        guard let range = remaining else {
            var headers = ["Content-Type": asset.mime, "X-Content-Type-Options": "nosniff", "Cache-Control": "no-store"]
            var status = 200
            var selected = 0..<asset.bytes
            if media {
                headers["Accept-Ranges"] = "bytes"
                if let value = request.value(forHTTPHeaderField: "Range") {
                    if let part = interval(value, size: asset.bytes) {
                        selected = part
                        status = 206
                        headers["Content-Range"] = "bytes \(part.lowerBound)-\(part.upperBound - 1)/\(asset.bytes)"
                    } else {
                        selected = 0..<0
                        status = 416
                        headers["Content-Range"] = "bytes */\(asset.bytes)"
                    }
                }
            }
            headers["Content-Length"] = String(selected.count)
            remaining = request.httpMethod == "HEAD" ? 0..<0 : selected
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            else { throw URLError(.badServerResponse) }
            return .response(response)
        }
        guard !range.isEmpty else { return nil }
        let part = media ? range.lowerBound..<min(range.upperBound, range.lowerBound + (512 << 10)) : range
        let data: Data
        if media && asset.bytes > 512 << 10 {
            data = try await document.read(path, asset, part)
        } else {
            let bytes = try await document.read(path, asset, nil)
            guard bytes.count == asset.bytes else { throw HTMLVisualError.digestMismatch }
            data = part.count == bytes.count ? bytes : bytes.subdata(in: part)
        }
        try Task.checkCancellation()
        guard data.count == part.count else { throw URLError(.badServerResponse) }
        remaining = part.upperBound..<range.upperBound
        return .data(data)
    }
}
