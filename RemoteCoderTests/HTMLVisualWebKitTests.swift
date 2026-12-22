import CryptoKit
import Foundation
import Network
import SwiftUI
import Testing
import UIKit
import UniformTypeIdentifiers
import WebKit
@testable import RemoteCoder

@Suite(.serialized)
@MainActor
struct HTMLVisualWebKitTests {
    private let webContent = HTMLVisualWebContent()
    private let theme = HTMLVisualTheme(fontSize: 17, text: "rgb(12, 34, 56)", secondaryText: "gray",
                                       background: "white", surface: "#eee", accent: "blue", isDark: false)

    @Test(.timeLimit(.minutes(1)))
    func admitsNetworkLoadsAndRunsEvalWasmAndWorkers() async throws {
        let server = try await VisualNetworkServer.start()
        defer { server.listener.cancel() }
        let endpoint = "http://127.0.0.1:\(server.port)"
        let source = """
            <title>Networked visual</title><body><div style="height:60px">Inline content</div>
            <script>document.addEventListener('securitypolicyviolation',event=>document.body.dataset.violations=(document.body.dataset.violations??'')+event.effectiveDirective+' ');</script>
            <img src="\(endpoint)/image"><script src="\(endpoint)/script"></script>
            <iframe src="\(endpoint)/frame"></iframe><link rel="stylesheet" href="\(endpoint)/style">
            <object data="\(endpoint)/object"></object>
            <script>
                const mark=(key,value)=>document.body.dataset[key]=String(value);
                fetch('\(endpoint)/fetch').catch(()=>{});
                try { new WebSocket('wss://127.0.0.1:\(server.port)/socket'); } catch {}
                mark('capture',isSecureContext && typeof navigator.mediaDevices?.getUserMedia === 'function');
                const context = new OfflineAudioContext(1,128,48000);
                const module = URL.createObjectURL(new Blob([
                    "registerProcessor('talk',class extends AudioWorkletProcessor { process() { return false; } })"
                ],{type:'text/javascript'}));
                context.audioWorklet.addModule(module).then(()=>{
                    new AudioWorkletNode(context,'talk');
                    mark('worklet','ok');
                }).catch(error=>mark('worklet',error)).finally(()=>URL.revokeObjectURL(module));
                mark('eval',eval('6*7'));
                WebAssembly.compile(new Uint8Array([0,97,115,109,1,0,0,0])).then(()=>mark('wasm','ok'),error=>mark('wasm',error));
                const worker=new Worker(URL.createObjectURL(new Blob(['postMessage(6*7)'],{type:'text/javascript'})));
                worker.onmessage=event=>mark('worker',event.data);worker.onerror=()=>mark('worker','error');
            </script></body>
            """
        let reference = try reference(source)
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, dialogs: HostHTMLDialogs(), onEvent: { _ in }, open: { _ in Issue.record("Resource loading must never open a native link") })
        let hosted = try await host(page, opacity: 1)
        defer { hosted.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        let marks = ["eval": "42", "wasm": "ok", "worker": "42", "capture": "true", "worklet": "ok"]
        let onlyObjectViolations = { (observed: [String: String]) in
            Set(observed["violations", default: ""].split(separator: " ")) == ["object-src"]
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var observed: [String: String] = [:]
        while ContinuousClock.now < deadline {
            observed = try await page.callJavaScript("return {...document.body.dataset};", contentWorld: .defaultClient) as? [String: String] ?? [:]
            if marks.allSatisfy({ observed[$0.key] == $0.value }), onlyObjectViolations(observed), server.paths.contains("/image") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(marks.allSatisfy { observed[$0.key] == $0.value } && onlyObjectViolations(observed) && server.paths.contains("/image"),
                "page \(observed), requests \(server.paths.sorted())")
        #expect(page.url == (try HTMLVisualWebContent.baseURL(for: reference)))
        #expect(try await page.callJavaScript("return typeof window.webkit?.messageHandlers?.rcVisual;", contentWorld: .page) as? String == "undefined")
    }

    @Test(.timeLimit(.minutes(1)))
    func revealsBeforeSlowNetworkResourcesFinishLoading() async throws {
        let server = try await VisualNetworkServer.start()
        defer { server.listener.cancel() }
        let source = """
            <body><p>Readable now</p><img id="late" width="40" height="40" src="http://127.0.0.1:\(server.port)/slow-image"></body>
            """
        let reference = try reference(source)
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: { _ in }, open: { _ in })
        let hosted = try await host(page, opacity: 1)
        defer { hosted.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        #expect(!server.paths.contains("/slow-image-sent"))
        try await wait { server.paths.contains("/slow-image-sent") }
        try await wait { try await page.callJavaScript("return document.getElementById('late').naturalWidth;", contentWorld: .defaultClient) as? Int == 1 }
    }

    @Test(.timeLimit(.minutes(1)))
    func isolatesHostPathsAndBlocksProgrammaticNavigation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let secret = directory.appendingPathComponent("private.js")
        try Data("window.hostSecret='exposed'".utf8).write(to: secret)
        let source = """
            <title>Confined</title><body><script src="private.js"></script><script src="\(secret.absoluteString)"></script>
            <a id="external" href="https://example.com/outside" target="_blank">Outside</a>
            <a id="anchor" href="#section">Section</a><p id="section">Section</p>
            <img id="image" alt="Pixel" src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==">
            <a id="download" download="pixel.png" href="data:image/png;base64,AA==">Download</a>
            <script>
                fetch('private.js').then(r=>r.text()).then(v=>window.hostSecret=v).catch(()=>{});
                fetch('\(secret.absoluteString)').then(r=>r.text()).then(v=>window.hostSecret=v).catch(()=>{});
            </script></body>
            """
        var links: [HTMLVisualOpenRequest] = []
        let reference = try reference(source)
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: { _ in }, open: { links.append($0) })
        let hosted = try await host(page, opacity: 1)
        defer { hosted.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        _ = try await page.callJavaScript("""
            document.getElementById('external').click();
            document.getElementById('image').click();
            document.getElementById('download').click();
            window.open('https://example.com/popup');
            location.href='https://example.com/programmatic';
            """, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(250))
        #expect(links.isEmpty)
        #expect(page.title == "Confined")
        #expect(page.url == (try HTMLVisualWebContent.baseURL(for: reference)))
        #expect(try await page.callJavaScript("return typeof window.hostSecret;", contentWorld: .page) as? String == "undefined")
        _ = try await page.callJavaScript("document.getElementById('anchor').click();", contentWorld: .page)
        try await wait { page.url?.fragment == "section" }
        #expect(links.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func readsDataAndPageBlobMediaThroughTheIsolatedWorldWithinTheLimit() async throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        let source = """
            <title>Media</title><body style="margin:0">
            <img id="data" style="display:block;margin-top:30px;width:40px;height:20px" src="data:image/png;base64,\(png)">
            <img id="blob">
            <script>
                const bytes = Uint8Array.from(atob('\(png)'), c => c.charCodeAt(0));
                document.getElementById('blob').src = URL.createObjectURL(new Blob([bytes], {type: 'image/png'}));
                document.body.dataset.large = URL.createObjectURL(new Blob([new Uint8Array(\(EmbeddedFile.maximumBytes + 1))]));
            </script></body>
            """
        var requests: [HTMLVisualOpenRequest] = []
        let reference = try reference(source)
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: { _ in }, open: { requests.append($0) })
        let hosted = try await host(page, opacity: 1)
        defer { hosted.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        _ = try await page.callJavaScript("""
            const image = document.getElementById('data'), generated = document.getElementById('blob');
            await rcVisualEmbed(image.src, 'Pixel', image);
            await rcVisualEmbed(document.body.dataset.large, 'Large', document.body);
            await rcVisualEmbed(generated.src, 'Generated', generated);
            """, contentWorld: .defaultClient)
        try await wait { requests.count == 2 }
        let opened = requests.compactMap { request -> (EmbeddedFileRequest, CGRect)? in
            guard case .embedded(let file, let frame) = request else { return nil }
            return (file, frame)
        }
        #expect(opened.map { $0.0.suggestedName } == ["Pixel", "Generated"])
        for (file, _) in opened {
            let (type, data) = try EmbeddedFile.decode(file.dataURL)
            #expect(type == .png)
            #expect(data == Data(base64Encoded: png))
        }
        #expect(opened.first?.1 == CGRect(x: 0, y: 30, width: 40, height: 20))
        try await Task.sleep(for: .milliseconds(100))
        #expect(requests.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func reportsIntrinsicHeightGrowthAndShrinkAndAppliesThemeWithoutReload() async throws {
        let source = "<title>Layout</title><body><div id='content' style='height:80px'>Content</div><input id='input'><button id='button'>Go</button><script>window.loads=(window.loads||0)+1</script></body>"
        let reference = try reference(source)
        var heights: [Double] = []
        var interaction: [Bool] = []
        var typing: [Bool] = []
        var settled = 0
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: {
            switch $0 {
            case .layout(let height): heights.append(height)
            case .interaction(let active): interaction.append(active)
            case .typing(let active): typing.append(active)
            case .settled: settled += 1
            }
        }, open: { _ in })
        let hosted = try await host(page, opacity: 1)
        defer { hosted.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        try await wait { !heights.isEmpty }
        let initial = try #require(heights.last)
        _ = try await page.callJavaScript("document.getElementById('content').style.height='240px';", contentWorld: .page)
        try await wait { (heights.last ?? 0) > initial + 100 }
        let grown = try #require(heights.last)
        _ = try await page.callJavaScript("document.getElementById('content').style.height='20px';", contentWorld: .page)
        try await wait { (heights.last ?? grown) < initial }
        let count = heights.count
        try await Task.sleep(for: .milliseconds(250))
        #expect(heights.count == count)
        #expect(heights.allSatisfy { $0.rounded() == $0 })
        _ = try await page.callJavaScript("document.getElementById('content').style.height='24000px';", contentWorld: .page)
        try await wait { heights.last == 20_000 }
        _ = try await page.callJavaScript("document.getElementById('content').style.height='20px';", contentWorld: .page)
        try await wait { (heights.last ?? 20_000) < initial }
        let next = HTMLVisualTheme(fontSize: 23, text: "rgb(80, 90, 100)", secondaryText: "gray", background: "black", surface: "#333", accent: "orange", isDark: true)
        try await HTMLVisualWebContent.apply(page, theme: next, viewerMargin: nil)
        #expect(try await page.callJavaScript("return getComputedStyle(document.body).fontSize;", contentWorld: .defaultClient) as? String == "23px")
        #expect(try await page.callJavaScript("return getComputedStyle(document.body).color;", contentWorld: .defaultClient) as? String == "rgb(80, 90, 100)")
        #expect(try await page.callJavaScript("return getComputedStyle(document.getElementById('input')).accentColor;", contentWorld: .defaultClient) as? String == "rgb(255, 165, 0)")
        #expect(try await page.callJavaScript("return window.loads;", contentWorld: .page) as? Int == 1)
        _ = try await page.callJavaScript("document.getElementById('input').focus();", contentWorld: .page)
        try await wait { interaction.last == true && typing == [true] }
        _ = try await page.callJavaScript("document.getElementById('input').blur();document.getElementById('input').dispatchEvent(new Event('change',{bubbles:true}));", contentWorld: .page)
        try await wait { interaction.last == false && typing == [true, false] && settled > 0 }
        _ = try await page.callJavaScript("document.getElementById('button').focus();", contentWorld: .page)
        try await wait { interaction.last == true }
        _ = try await page.callJavaScript("document.getElementById('button').blur();", contentWorld: .page)
        try await wait { interaction.last == false }
        #expect(typing == [true, false])
        _ = try await page.callJavaScript("const range=document.createRange();range.selectNodeContents(document.getElementById('content'));document.getSelection().addRange(range);", contentWorld: .page)
        try await wait { interaction.last == true }
        _ = try await page.callJavaScript("document.getSelection().removeAllRanges();", contentWorld: .page)
        try await wait { interaction.last == false }
    }

    @Test(.timeLimit(.minutes(1)))
    func carriesTheScrollOffsetToAPageThatReachesItsHeightLate() async throws {
        let earlier = "<body><div style='height:3000px'>Earlier</div></body>"
        let earlierReference = try reference(earlier)
        let first = try await webContent.make(reference: earlierReference, theme: theme, channel: nil, onEvent: { _ in }, open: { _ in })
        let firstHost = try await host(first, opacity: 1)
        defer { firstHost.close(); first.stopLoading() }
        try await HTMLVisualWebContent.load(first, html: earlier, reference: earlierReference)
        try await HTMLVisualWebContent.apply(first, theme: theme, viewerMargin: 16)
        _ = try await first.callJavaScript("scrollTo(0, 1200);", contentWorld: .page)
        let offset = try #require(await HTMLVisualWebContent.scrollOffset(of: first))
        #expect(offset == CGPoint(x: 0, y: 1200))
        firstHost.close()

        let later = "<body><div id='content' style='height:100px'>Later</div><script>setTimeout(()=>document.getElementById('content').style.height='3000px',300)</script></body>"
        let laterReference = try reference(later)
        let second = try await webContent.make(reference: laterReference, theme: theme, channel: nil, onEvent: { _ in }, open: { _ in })
        let secondHost = try await host(second, opacity: 1)
        defer { secondHost.close(); second.stopLoading() }
        try await HTMLVisualWebContent.load(second, html: later, reference: laterReference)
        try await HTMLVisualWebContent.apply(second, theme: theme, viewerMargin: 16)
        await HTMLVisualWebContent.scroll(second, to: offset)
        try await wait { await HTMLVisualWebContent.scrollOffset(of: second) == offset }
    }

    @Test(.timeLimit(.minutes(1)))
    func viewerPageKeepsItsMarginInsideAndNeverScrollsSideways() async throws {
        let source = "<body><div id='content' style='height:3000px'>Content</div><div style='width:2000px;height:20px'>Wide</div></body>"
        let reference = try reference(source)
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: { _ in }, open: { _ in })
        let host = try await host(page, opacity: 1)
        defer { host.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        try await HTMLVisualWebContent.apply(page, theme: theme, viewerMargin: 16)
        let measure = "const box=document.getElementById('content').getBoundingClientRect();return [box.left, innerWidth - box.right, document.documentElement.getBoundingClientRect().height];"
        let before = try #require(try await page.callJavaScript(measure, contentWorld: .page) as? [Double])
        #expect(before[0] == 16)
        #expect(before[1] == 16)

        await HTMLVisualWebContent.setBottomInset(34, on: page)
        let after = try #require(try await page.callJavaScript(measure, contentWorld: .page) as? [Double])
        #expect(after[2] == before[2] + 34)

        let style = try #require(try await page.callJavaScript(
            "const style=getComputedStyle(document.documentElement);return [style.overflowX, style.overflowY, style.touchAction];",
            contentWorld: .page) as? [String])
        #expect(style == ["hidden", "auto", "pan-y pinch-zoom"])
    }

    @Test(.timeLimit(.minutes(1)))
    func reportsHeightBeforeTransparentWebViewIsRevealed() async throws {
        let source = "<body><div style='height:80px'>Content</div></body>"
        let reference = try reference(source)
        var height: Double?
        var reports = 0
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: {
            if case .layout(let measured) = $0 { height = measured; reports += 1 }
        }, open: { _ in })
        let hosted = try await host(page, opacity: 0)
        defer { hosted.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        try await wait { height == 80 }
        _ = try await page.callJavaScript("globalThis.requestAnimationFrame=()=>{throw new Error('Animation frames unavailable')};", contentWorld: .defaultClient)
        _ = try await page.callJavaScript("document.querySelector('div').style.height='210px';", contentWorld: .page)
        try await wait { height == 210 }
        let before = reports
        try await HTMLVisualWebContent.apply(page, theme: theme, viewerMargin: nil)
        try await wait { reports > before }
        #expect(height == 210)
        #expect(try await page.callJavaScript("return typeof globalThis.rcVisualMeasure;", contentWorld: .page) as? String == "undefined")
    }

    @Test(.timeLimit(.minutes(1)))
    func inlineWebViewClipsTallContentAndExpansionRestoresScrolling() async throws {
        let source = "<body><div style='height:2000px'>Tall content</div></body>"
        let reference = try reference(source)
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: { _ in }, open: { _ in })
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: WebView(page).frame(width: 320, height: 600))
        window.show(controller)
        defer { window.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        try await wait { webView(in: controller.view) != nil }
        let native = try #require(webView(in: controller.view))
        #expect(native.bounds.height == 600)
        #expect(try await page.callJavaScript("return getComputedStyle(document.documentElement).overflow;", contentWorld: .defaultClient) as? String == "clip")
        try await HTMLVisualWebContent.apply(page, theme: theme, viewerMargin: 16)
        _ = try await page.callJavaScript("window.scrollTo(0,1200);", contentWorld: .page)
        try await wait { try await page.callJavaScript("return window.scrollY;", contentWorld: .defaultClient) as? Int == 1200 }
        try await HTMLVisualWebContent.apply(page, theme: theme, viewerMargin: nil)
        #expect(try await page.callJavaScript("return window.scrollY;", contentWorld: .defaultClient) as? Int == 0)
        #expect(try await page.callJavaScript("return document.body.getBoundingClientRect().height;", contentWorld: .defaultClient) as? Int == 2000)
    }

    @Test(.timeLimit(.minutes(1)))
    func keepsDiscardableBrowserStoragePerVisualAndPreservesInlineCanvasResources() async throws {
        let source = "<body>Storing visual</body>"
        let reference = try reference(source)
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: { _ in }, open: { _ in })
        defer { page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        let values = try #require(try await page.callJavaScript("""
            const results = {};
            for (const name of ['localStorage','sessionStorage']) {
                try { window[name].setItem('visual-test','value'); results[name]=window[name].getItem('visual-test'); }
                catch (error) { results[name]=error.name; }
            }
            results.indexedDB = await new Promise(resolve => {
                try {
                    const request = indexedDB.open('visual-test');
                    request.onerror = () => resolve(request.error.name);
                    request.onsuccess = () => { request.result.close(); resolve('allowed'); };
                } catch (error) { resolve(error.name); }
            });
            const image = new Image();
            const url = URL.createObjectURL(new Blob(['<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"><rect width="1" height="1" fill="red"/></svg>'],{type:'image/svg+xml'}));
            try {
                await new Promise((resolve,reject) => { image.onload=resolve;image.onerror=reject;image.src=url; });
                const canvas = document.createElement('canvas'); canvas.width=1;canvas.height=1;
                const context = canvas.getContext('2d'); context.drawImage(image,0,0);
                results.pixel = Array.from(context.getImageData(0,0,1,1).data);
            } finally { URL.revokeObjectURL(url); }
            return results;
            """, contentWorld: .page) as? [String: Any])
        #expect(values["localStorage"] as? String == "value")
        #expect(values["sessionStorage"] as? String == "value")
        #expect(values["indexedDB"] as? String == "allowed")
        #expect(values["pixel"] as? [Int] == [255, 0, 0, 255])

        let otherSource = "<body>Other visual</body>"
        let otherReference = try self.reference(otherSource)
        let other = try await webContent.make(reference: otherReference, theme: theme, channel: nil, onEvent: { _ in }, open: { _ in })
        defer { other.stopLoading() }
        try await HTMLVisualWebContent.load(other, html: otherSource, reference: otherReference)
        #expect(try await other.callJavaScript("return localStorage.getItem('visual-test') === null;", contentWorld: .page) as? Bool == true)

        await webContent.discardStorage()
        let reopened = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: { _ in }, open: { _ in })
        defer { reopened.stopLoading() }
        try await HTMLVisualWebContent.load(reopened, html: source, reference: reference)
        #expect(try await reopened.callJavaScript("return localStorage.getItem('visual-test') === null;", contentWorld: .page) as? Bool == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func reportsScriptErrorsWithTheirMessageAndSourceLine() async throws {
        let source = "<body>\n<script>\naddEventListener('error',event=>document.body.dataset.error=event.message+'@'+event.lineno);\nmissingFunction();\n</script></body>"
        let reference = try reference(source)
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil, onEvent: { _ in }, open: { _ in })
        defer { page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: source, reference: reference)
        let error = try await page.callJavaScript("return document.body.dataset.error;", contentWorld: .page) as? String
        #expect(error?.contains("missingFunction") == true && error?.hasSuffix("@4") == true, "\(error ?? "none")")
    }

    @Test(.timeLimit(.minutes(1)))
    func pageStateStaysOpaqueUntilTheBridgeDeliversIt() async throws {
        let html = "<body>Visual</body>"
        let reference = try reference(html)
        var saves: [String] = []
        var loads = 0
        var timeouts: [Duration?] = []
        var live: [VisualCommand] = []
        let channel = VisualPageChannel(send: { _ in Issue.record("A programmatic send escaped the trusted gesture guard") },
            load: { loads += 1; return #"{"done":[2]}"# }, save: { json in Task { saves.append(json) } },
            run: { command in
                #expect(command.argv == ["git", "status"])
                #expect(command.cwd == nil)
                timeouts.append(command.timeout)
                return VisualCommandResult(exitCode: 0, stdout: "clean", stderr: "")
            }, commands: VisualLiveCommands { command in
                live.append(command)
                return LiveCommand(connect: { throw LiveCommandFailure(errorDescription: "No host.") }) { _ in }
            }, report: { _ in })
        let page = try await webContent.make(reference: reference, theme: theme, channel: channel,
            onEvent: { _ in }, open: { _ in })
        let hosted = try await host(page, opacity: 1)
        defer { hosted.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: html, reference: reference)
        let loaded = try await page.callJavaScript(
            "return (await Promise.all([remotecoder.load(), remotecoder.load()])).map(value => value.done[0]);",
            contentWorld: .page) as? [Int]
        #expect(loaded == [2, 2])
        #expect(loads == 1)
        let command = try await page.callJavaScript(
            "return (await remotecoder.run(['git','status'],{timeoutMs:200000})).stdout;", contentWorld: .page) as? String
        #expect(command == "clean")
        let optionCases = try await page.callJavaScript("""
            return [
                (await remotecoder.run(['git','status'], null)).stdout,
                (await remotecoder.run(['git','status'], {cwd:null, timeoutMs:21.5})).stdout,
                await remotecoder.run(['git','status'], {timeoutMs:true}).catch(error => error.message)
            ];
            """, contentWorld: .page) as? [String]
        #expect(optionCases == ["clean", "clean", "run timeoutMs must be a finite number."])
        #expect(timeouts == [.seconds(200), nil, .milliseconds(21.5)])
        let liveCases = try await page.callJavaScript("""
            const failure = options => remotecoder.run(['tail','-f','log'], options).catch(error => error.message);
            return [await failure({onText() {}}), await failure({onText() {}, onBytes() {}}),
                    await failure({signal: AbortSignal.abort(new Error('left'))})];
            """, contentWorld: .page) as? [String]
        #expect(liveCases == ["No host.", "run takes onText or onBytes, not both.", "left"])
        #expect(live.map(\.argv) == [["tail", "-f", "log"]])
        #expect(live.first?.timeout == nil)
        channel.commands.isPaused = true
        let whileHidden = try await page.callJavaScript(
            "return await remotecoder.run(['tail','-f','log'], {onText() {}}).catch(error => error.name);",
            contentWorld: .page) as? String
        #expect(whileHidden == "AbortError")
        #expect(live.count == 1)
        #expect(channel.commands.count == 0)
        let blocked = try await page.callJavaScript(
            "return await remotecoder.send('blocked').catch(error => error.message);", contentWorld: .page) as? String
        #expect(blocked == "Sending needs a tap.")
        try await page.callJavaScript("await remotecoder.save({done:[3]});", contentWorld: .page)
        #expect(saves == [#"{"done":[3]}"#])
        try await page.callJavaScript("""
            addEventListener('remotecoderstate', event => { document.body.dataset.changed = event.detail.done[0]; });
            """, contentWorld: .page)
        await HTMLVisualWebContent.deliverState(json: #"{"done":[4]}"#, to: page)
        let changed = try await page.callJavaScript("return document.body.dataset.changed;", contentWorld: .page) as? String
        #expect(changed == "4")
    }

    @Test(.timeLimit(.minutes(1)))
    func pageWorldCannotPostTrustedLinkOrOpenMessages() async throws {
        let html = "<body>Visual</body>"
        let reference = try reference(html)
        var opened = 0
        let page = try await webContent.make(reference: reference, theme: theme, channel: nil,
            onEvent: { _ in }, open: { _ in opened += 1 })
        let hosted = try await host(page, opacity: 1)
        defer { hosted.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: html, reference: reference)
        let errors = try await page.callJavaScript("""
            function probe(request) {
                return new Promise(resolve => {
                    document.addEventListener('rcvisualresult', event => {
                        resolve(JSON.parse(event.detail).error);
                    }, {once: true});
                    document.dispatchEvent(new CustomEvent('rcvisualrequest', {detail: JSON.stringify(request)}));
                });
            }
            return [await probe({id: 700, kind: 'link', url: 'https://example.invalid/'}),
                    await probe({id: 701, kind: 'open', url: 'data:text/plain,hello', name: 'hello.txt',
                                 frame: [0, 0, 30, 30]})];
            """, contentWorld: .page) as? [String]
        #expect(errors == Array(repeating: "Unauthorized visual message.", count: 2))
        #expect(opened == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func sendPostsPendingSaveBeforeRequestingTheMessage() async throws {
        let html = "<body>Visual</body>"
        let reference = try reference(html)
        let channel = VisualPageChannel(send: { _ in Issue.record("Missing gesture") }, load: { nil },
            save: { _ in Task { try await Task.sleep(for: .seconds(1)) } },
            run: { _ in throw VisualPageChannel.Unavailable() },
            commands: VisualLiveCommands { _ in throw VisualPageChannel.Unavailable() }, report: { _ in })
        let page = try await webContent.make(reference: reference, theme: theme, channel: channel,
            onEvent: { _ in }, open: { _ in })
        let hosted = try await host(page, opacity: 1)
        defer { hosted.close(); page.stopLoading() }
        try await HTMLVisualWebContent.load(page, html: html, reference: reference)
        let result = try await page.callJavaScript("""
            const order = [];
            document.addEventListener('rcvisualrequest', event => order.push(JSON.parse(event.detail).kind));
            void remotecoder.save({score: 4}).catch(() => {});
            const sending = remotecoder.send('Continue').catch(error => error.message);
            return [order.join(','), await sending];
            """, contentWorld: .page) as? [String]
        #expect(result == ["save,send", "Sending needs a tap."])
    }

    @Test(.timeLimit(.minutes(1)))
    func microphoneChoiceSpansLiveVersionsAndRevocationOnlyRetiresGrantedPages() async throws {
        let scope = AppStorageScope.benchmark()
        defer { scope.defaults.removePersistentDomain(forName: scope.defaultsDomainName) }
        let microphone = VisualMicrophone(defaults: scope.defaults) { true }
        let inline = HTMLVisualInstance(surface: .inline)
        let viewer = HTMLVisualInstance(surface: .viewer)
        let first = UUID(), second = UUID()
        let dialogs = HostHTMLDialogs()
        inline.dialogs = dialogs
        viewer.dialogs = HostHTMLDialogs()
        inline.requestID = first
        viewer.requestID = second
        let probe = VisualOriginProbe()
        for (instance, html) in [(inline, "<body>One"), (viewer, "<body>Two")] {
            let ref = try reference(html)
            let page = try await webContent.make(reference: ref, theme: theme, channel: nil, dialogs: instance.dialogs,
                onEvent: { _ in }, open: { _ in }, onRegistration: { $0.add(probe, name: "origin") })
            instance.page = page
            let window = try await host(page, opacity: 1)
            defer { window.close() }
            try await HTMLVisualWebContent.load(page, html: html, reference: ref)
            try await page.callJavaScript("window.webkit.messageHandlers.origin.postMessage(true)", contentWorld: .page)
            try await wait { probe.origins.count == (instance === inline ? 1 : 2) }
            instance.status = .live
            instance.setMicrophoneVisibility(true)
        }
        let a = probe.origins[0], b = probe.origins[1]
        #expect(a.port == 0)
        let origin = try HTMLVisualWebContent.baseURL(for: reference("<body>One"))
        func decide(_ permission: WebPage.DeviceSensorAuthorization.Permission, _ main: Bool,
                    _ frame: WKSecurityOrigin, _ requester: WKSecurityOrigin) async -> WKPermissionDecision {
            await HTMLVisualWebContent.sensorDecision(permission, isMainFrame: main, frameOrigin: frame,
                requester: requester, origin: origin) { await microphone.request(for: inline, id: first) }
        }
        let mic = WebPage.DeviceSensorAuthorization.Permission.mediaCapture(.microphone)
        #expect(await decide(mic, false, a, a) == .deny)
        #expect(await decide(mic, true, a, b) == .deny)
        #expect(await decide(mic, true, b, a) == .deny)
        #expect(await decide(.mediaCapture(.camera), true, a, a) == .prompt)
        #expect(await decide(.mediaCapture(.cameraAndMicrophone), true, a, a) == .prompt)
        #expect(await decide(.deviceOrientationAndMotion, true, a, a) == .prompt)
        let request = Task { await decide(mic, true, a, a) }
        try await wait { dialogs.request != nil }
        let id = try #require(dialogs.request?.id)
        let concurrent = Task.immediate { await microphone.request(for: viewer, id: second) }
        dialogs.answerVisualMicrophone(id, allow: true)
        #expect(await request.value == .grant)
        #expect(await concurrent.value)
        #expect(await decide(mic, true, a, a) == .grant)
        #expect(viewer.dialogs?.request == nil)
        let relaunched = VisualMicrophone(defaults: scope.defaults) { true }
        #expect(await relaunched.request(for: viewer, id: second))
        let unavailable = VisualMicrophone(defaults: scope.defaults) { false }
        #expect(await !unavailable.request(for: inline, id: first))
        await microphone.retire(first)
        microphone.setChoice(.deny)
        #expect(inline.microphoneRevision == 0)
        #expect(viewer.microphoneRevision == 1)
        #expect(await !microphone.request(for: viewer, id: second))
        #expect(VisualMicrophone(defaults: scope.defaults) { true }.choice == .deny)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledOrHiddenVisualNeverDecidesMicrophoneConsent() async throws {
        let scope = AppStorageScope.benchmark()
        defer { scope.defaults.removePersistentDomain(forName: scope.defaultsDomainName) }
        let mic = VisualMicrophone(defaults: scope.defaults) { true }
        let instance = HTMLVisualInstance(surface: .inline)
        let id = UUID()
        instance.requestID = id
        instance.page = WebPage()
        instance.status = .live
        let dialogs = HostHTMLDialogs()
        instance.dialogs = dialogs
        instance.setMicrophoneVisibility(true)
        instance.setMicrophoneVisibility(false)
        #expect(await !mic.request(for: instance, id: id))
        instance.setMicrophoneVisibility(true)
        instance.preparing = true
        #expect(await !mic.request(for: instance, id: id))
        instance.preparing = false
        let pending = Task { await mic.request(for: instance, id: id) }
        try await wait { dialogs.request != nil }
        let stale = try #require(dialogs.request?.id)
        dialogs.cancel()
        #expect(await !pending.value)
        #expect(mic.choice == .ask)
        let retry = Task { await mic.request(for: instance, id: id) }
        try await wait { dialogs.request != nil }
        dialogs.answerVisualMicrophone(stale, allow: true)
        let current = try #require(dialogs.request?.id)
        instance.setMicrophoneVisibility(false)
        dialogs.answerVisualMicrophone(current, allow: true)
        #expect(await !retry.value)
        #expect(VisualMicrophone(defaults: scope.defaults) { true }.choice == .allow)
        instance.setMicrophoneVisibility(true)
        mic.setChoice(.ask)
        let denied = Task { await mic.request(for: instance, id: id) }
        try await wait { dialogs.request != nil }
        dialogs.answerVisualMicrophone(try #require(dialogs.request?.id), allow: false)
        #expect(await !denied.value)
        #expect(VisualMicrophone(defaults: scope.defaults) { true }.choice == .deny)
    }

    @Test(.timeLimit(.minutes(1)))
    func loadTimeMicrophoneRequestWaitsForPresentationAndHandsOffOnRetirement() async throws {
        let scope = AppStorageScope.benchmark()
        defer { scope.defaults.removePersistentDomain(forName: scope.defaultsDomainName) }
        let mic = VisualMicrophone(defaults: scope.defaults) { true }
        let inline = HTMLVisualInstance(surface: .inline)
        let viewer = HTMLVisualInstance(surface: .viewer)
        let first = UUID(), second = UUID()
        let dialogs = HostHTMLDialogs(), expanded = HostHTMLDialogs()
        inline.dialogs = dialogs
        inline.requestID = first
        inline.page = WebPage()
        inline.status = .loading
        let loading = Task.immediate { await mic.request(for: inline, id: first) }
        inline.setMicrophoneVisibility(true)
        inline.status = .live
        try await wait { dialogs.request != nil }
        viewer.dialogs = expanded
        viewer.requestID = second
        viewer.page = WebPage()
        viewer.status = .live
        let covered = Task.immediate { await mic.request(for: viewer, id: second) }
        viewer.setMicrophoneVisibility(true)
        let visible = Task.immediate { await mic.request(for: viewer, id: second) }
        inline.retirePage()
        dialogs.cancel()
        #expect(await !loading.value)
        try await wait { expanded.request != nil }
        expanded.answerVisualMicrophone(try #require(expanded.request?.id), allow: true)
        #expect(await covered.value)
        #expect(await visible.value)
        inline.page = WebPage()
        inline.status = .loading
        let retired = Task.immediate { await mic.request(for: inline, id: first) }
        inline.retirePage()
        #expect(await !retired.value)
    }

    @Test(.timeLimit(.minutes(1)))
    func moduleAndJSONUseTheVersionOrigin() async throws {
        let source = "<body><script type=module src='js/module.mjs'></script>"
        let script = "document.body.dataset.value=(await (await fetch('./value.json')).json()).answer"
        let files = ["index.html": source, "js/module.mjs": script, "value.json": "{\"answer\":42}"]
        let records = files.mapValues { value in
            ["sha256": VisualManifest.digest(Data(value.utf8)), "bytes": value.utf8.count,
             "mime": value == script ? "text/javascript" : "text/plain"] as [String: Any]
        }
        let raw = try JSONSerialization.data(withJSONObject: ["version": 1, "entry": "index.html", "files": records])
        let id = try reference(String(decoding: raw, as: UTF8.self))
        let version = try VisualManifest.decode(raw, for: id)
        let document = try await VisualDocument(manifest: version) { path, asset, _ in
            guard let body = files[path] else { throw URLError(.fileDoesNotExist) }
            let data = Data(body.utf8)
            try asset.verify(data)
            return data
        }
        let page = try await webContent.make(reference: id, theme: theme, resources: document, channel: nil,
                                             onEvent: { _ in }, open: { _ in })
        try await HTMLVisualWebContent.load(page, html: source, reference: id)
        try await wait { try await page.callJavaScript("return document.body.dataset.value", contentWorld: .page) as? String == "42" }
    }

    @Test(arguments: [("image/jpeg", [1_300_000]), ("video/mp4", [512 << 10, 512 << 10, 1_300_000 - (1 << 20)])])
    func deliversWholeFilesExceptMedia(mime: String, parts: [Int]) async throws {
        let source = "<body></body>"
        let bodies = ["index.html": Data(source.utf8), "asset": Data(repeating: 7, count: 1_300_000)]
        let records = bodies.mapValues { ["sha256": VisualManifest.digest($0), "bytes": $0.count, "mime": mime] as [String: Any] }
        let raw = try JSONSerialization.data(withJSONObject: ["version": 1, "entry": "index.html", "files": records])
        let id = try reference(String(decoding: raw, as: UTF8.self))
        let document = try await VisualDocument(manifest: VisualManifest.decode(raw, for: id)) { path, _, range in
            guard let body = bodies[path] else { throw URLError(.fileDoesNotExist) }
            return range.map { body.subdata(in: $0) } ?? body
        }
        let origin = try HTMLVisualWebContent.baseURL(for: id)
        var delivered: [Int] = []
        for try await result in VisualResources(origin: origin, document: document)
            .reply(for: URLRequest(url: origin.appending(path: "asset"))) {
            if case .data(let data) = result { delivered.append(data.count) }
        }
        #expect(delivered == parts)
    }

    private func reference(_ source: String) throws -> HTMLVisualReference {
        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = try #require(URL(string: "rc-visual:" + digest))
        return try #require(HTMLVisualReference(url: url))
    }

    private func webView(in view: UIView) -> WKWebView? {
        if let web = view as? WKWebView { return web }
        for child in view.subviews {
            if let web = webView(in: child) { return web }
        }
        return nil
    }

    private func host(_ page: WebPage, opacity: Double) async throws -> HostedWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        scene.keyWindow?.endEditing(true)
        let window = HostedWindow(scene: scene)
        let controller = UIHostingController(rootView: WebView(page).frame(width: 320, height: 600).opacity(opacity).environment(\.scenePhase, .active))
        window.show(controller)
        try await wait { controller.view.window != nil }
        return window
    }

    private func wait(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try await !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(try await condition())
    }
}

@MainActor
private final class VisualOriginProbe: NSObject, WKScriptMessageHandler {
    var origins: [WKSecurityOrigin] = []

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        origins.append(message.frameInfo.securityOrigin)
    }
}

@MainActor
private final class VisualNetworkServer {
    let listener: NWListener
    private(set) var port: UInt16 = 0
    private(set) var paths: Set<String> = []
    private var started = false

    private init() throws { listener = try NWListener(using: .tcp) }

    static func start() async throws -> VisualNetworkServer {
        let server = try VisualNetworkServer()
        server.listener.newConnectionHandler = { [weak server] connection in
            Task { @MainActor in
                guard let server else { connection.cancel(); return }
                connection.start(queue: .main)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                    let line = data.flatMap { String(data: $0, encoding: .utf8)?.split(separator: "\r\n").first }
                    let path = line?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                    let gif = path == "/slow-image"
                    let body = gif ? Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")! : Data("ok".utf8)
                    let response = Data("HTTP/1.1 200 OK\r\nContent-Type: \(gif ? "image/gif" : "text/plain")\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
                    Task { @MainActor in
                        server.paths.insert(path)
                        if path == "/slow-image" { try? await Task.sleep(for: .seconds(3)); server.paths.insert("/slow-image-sent") }
                        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                    }
                }
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            server.listener.stateUpdateHandler = { [weak server] state in
                Task { @MainActor in
                    guard let server, !server.started else { return }
                    switch state {
                    case .ready:
                        server.started = true
                        guard let port = server.listener.port?.rawValue else { continuation.resume(throwing: URLError(.cannotConnectToHost)); return }
                        server.port = port
                        continuation.resume()
                    case .failed(let error): server.started = true; continuation.resume(throwing: error)
                    default: break
                    }
                }
            }
            server.listener.start(queue: .main)
        }
        return server
    }
}

