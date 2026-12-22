import AppKit
import SwiftUI
import WebKit

private enum TryMessage: Encodable {
    case log(line: String)
    case shot(image: String)
    case finished(failure: String?)
}

@MainActor
final class VisualTry: NSObject, WKScriptMessageHandlerWithReply {
    private static let height = 780.0
    private static let seconds = 60
    private static let maximumShots = 3
    private let subject: PreviewSubject
    private let script: PreviewRequest.Script
    private var state: PreviewRequest.State
    private var preview: PreviewPage?
    private var pageError: String?
    private var saves = 0
    private var shots = 0
    private var events = 0
    private var opened = 0
    private var unfinished: [Int: String] = [:]
    private lazy var commands = VisualLiveCommands { [unowned self] in try open($0) }

    init(subject: PreviewSubject, state: PreviewRequest.State, script: PreviewRequest.Script) {
        self.subject = subject
        self.state = state
        self.script = script
    }

    func run() async {
        do {
            let preview = try await PreviewPage(subject, theme: PreviewPage.light.value, height: Self.height, channel: channel,
                onProblem: { [unowned self] in note($0) }) { controller in
                controller.addScriptMessageHandler(self, contentWorld: .page, name: "rcTry")
                controller.addUserScript(WKUserScript(source: Self.buttonsScript, injectionTime: .atDocumentStart,
                    forMainFrameOnly: true, in: .page))
            }
            self.preview = preview
            if try await !preview.settled().visible {
                log("The page was hidden on this Mac, so animation and timers did not run.")
            }
            let deadline = Task {
                try await Task.sleep(for: .seconds(Self.seconds))
                await finish("the script did not finish within \(Self.seconds) seconds")
                exit(0)
            }
            let result = try await preview.page.callJavaScript(Self.driverScript, arguments: ["source": script.source],
                contentWorld: .page) as? [String: Any]
            deadline.cancel()
            if let value = result?["value"] as? String { log("returned \(value)") }
            await finish(result?["failure"] as? String)
        } catch {
            await finish("the page stopped responding: \(error.localizedDescription)")
        }
    }

    private var channel: VisualPageChannel {
        VisualPageChannel(
            send: { [unowned self] in log("send() recorded, not sent: \($0.prefix(300))") },
            load: { [unowned self] in try state.value() },
            save: { [unowned self] json in
                state = .known(json: json)
                saves += 1
                return Task {}
            },
            run: { [unowned self] in try await collect(open($0)) },
            commands: commands,
            report: { _ in })
    }

    private func open(_ command: VisualCommand) throws -> LiveCommand {
        let name = String(command.argv.joined(separator: " ").prefix(120))
        switch script.commands {
        case .refused(let reason):
            log("run() refused for \(name): \(reason)")
            throw PreviewError("Commands are refused in this try: \(reason).")
        case .server(let url, let token, let directory):
            let folder = URL(filePath: directory, directoryHint: .isDirectory)
            let request = try LiveCommand.request(LiveCommandRequest(command: command.argv,
                cwd: command.cwd.map { URL(filePath: $0, relativeTo: folder).standardizedFileURL.path } ?? directory,
                timeoutMs: command.timeout.map { Int($0 / .milliseconds(1)) }), url: url, token: token)
            opened += 1
            let id = opened
            unfinished[id] = name
            return LiveCommand(connect: { try await URLSession.shared.bytes(for: request) }) { [weak self] end in
                let outcome = end.exitCode.map { "exited \($0)" } ?? "stopped"
                let errors = end.errorTail.isEmpty ? "" : ", stderr: \(end.errorTail)"
                let line = "ran \(name): \(outcome) after \(String(format: "%.1f", end.duration / .seconds(1))) s\(errors)"
                Task { @MainActor in
                    guard let self, self.unfinished.removeValue(forKey: id) != nil else { return }
                    self.log(line)
                }
            }
        }
    }

    private func collect(_ command: LiveCommand) async throws -> VisualCommandResult {
        var stdout = Data()
        var stderr = Data()
        while true {
            switch try await command.next() {
            case .output(.stdout, let data): stdout.append(data.prefix(1 << 20 - stdout.count))
            case .output(.stderr, let data): stderr.append(data.prefix(1 << 20 - stderr.count))
            case .exit(let code):
                return VisualCommandResult(exitCode: code, stdout: String(decoding: stdout, as: UTF8.self),
                                           stderr: String(decoding: stderr, as: UTF8.self))
            }
        }
    }

    private func note(_ problem: Problem) {
        let line = [problem.kind, problem.location.map { "at \($0)" }].compactMap(\.self).joined(separator: " ") + ": \(problem.message)"
        log(line)
        if pageError == nil, ["error", "rejection"].contains(problem.kind) { pageError = "the page threw an uncaught \(line)" }
    }

    private func log(_ line: String) {
        try? VisualPreview.emit(TryMessage.log(line: String(line.replacing("\n", with: " ").prefix(400))))
    }

    private func finish(_ failure: String?) async {
        for (_, name) in unfinished.sorted(by: { $0.key < $1.key }) { log("ran \(name): still running at the end, then stopped") }
        unfinished = [:]
        if saves > 0 { log("save() was called \(saves == 1 ? "once" : "\(saves) times"); nothing was stored.") }
        do { try await capture("end") } catch { log("the final screenshot failed: \(error.localizedDescription)") }
        try? VisualPreview.emit(TryMessage.finished(failure: failure ?? pageError))
    }

    private func capture(_ label: String) async throws {
        guard let preview else { return }
        try await preview.nextFrame()
        let data = try await preview.page.exported(as: .image(region: .rect(CGRect(x: 0, y: 0, width: PreviewPage.width, height: Self.height))))
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw PreviewError("the page exported no image") }
        try VisualPreview.emit(TryMessage.shot(image: jpeg(image).base64EncodedString()))
        log("screenshot \(label)")
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String else {
            return replyHandler(nil, "unreadable request")
        }
        let types: [String: NSEvent.EventType] = ["down": .leftMouseDown, "move": .leftMouseDragged, "up": .leftMouseUp]
        if let type = types[op], let x = body["x"] as? Double, let y = body["y"] as? Double {
            post(type, at: CGPoint(x: x, y: Self.height - y))
            return replyHandler(nil, nil)
        }
        guard op == "shot" else { return replyHandler(nil, "unreadable request") }
        guard shots < Self.maximumShots else {
            return replyHandler(nil, "shot works \(Self.maximumShots) times; the end is always captured")
        }
        shots += 1
        let label = body["label"] as? String ?? ""
        Task {
            do {
                try await capture(label)
                replyHandler(nil, nil)
            } catch { replyHandler(nil, error.localizedDescription) }
        }
    }

    private func post(_ type: NSEvent.EventType, at location: CGPoint) {
        guard let window = preview?.window else { return }
        events += 1
        NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: events, clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1).map(window.sendEvent)
    }

    private static let buttonsScript = """
        (() => {
            const native = Object.getOwnPropertyDescriptor(MouseEvent.prototype, 'buttons');
            let held = 0;
            for (const [type, value] of [['pointerdown', 1], ['mousedown', 1], ['pointerup', 0], ['mouseup', 0], ['pointercancel', 0]])
                addEventListener(type, () => { held = value; }, true);
            Object.defineProperty(MouseEvent.prototype, 'buttons', {get() { return held || native.get.call(this); }});
        })();
        """

    private static let driverScript = """
        const native = body => window.webkit.messageHandlers.rcTry.postMessage(body);
        const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
        const frame = () => Promise.race([pause(200), new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))]);
        const name = target => typeof target === 'string' ? target : target?.cloneNode?.(false).outerHTML?.slice(0, 80) ?? String(target);
        const until = async (check, ms = 5000) => {
            const deadline = performance.now() + ms;
            for (;;) {
                let problem;
                try {
                    const value = await check();
                    if (value) return value;
                } catch (error) { problem = error; }
                if (performance.now() >= deadline)
                    throw problem ?? new Error('still false after ' + ms + ' ms: ' + check);
                await pause(50);
            }
        };
        const at = (box, [x, y]) => ({x: box.left + box.width * x, y: box.top + box.height * y});
        const reach = (target, spot) => {
            const element = typeof target === 'string' ? document.querySelector(target) : target;
            if (!(element instanceof Element)) throw new Error('nothing matches ' + name(target));
            let box = element.getBoundingClientRect();
            if (!box.width || !box.height) throw new Error(name(target) + ' is hidden');
            let point = at(box, spot);
            if (point.x < 0 || point.y < 0 || point.x >= innerWidth || point.y >= innerHeight) {
                element.scrollIntoView({block: 'center', inline: 'nearest', behavior: 'instant'});
                box = element.getBoundingClientRect();
                point = at(box, spot);
            }
            const hit = document.elementFromPoint(point.x, point.y);
            if (!hit || !element.contains(hit)) throw new Error(name(target) + ' is ' + (hit ? 'covered by ' + name(hit) : 'off screen'));
            return box;
        };
        const press = async (target, from, to) => {
            const box = await until(() => reach(target, from));
            const released = new Promise(resolve => {
                for (const type of ['pointerup', 'pointercancel']) addEventListener(type, resolve, {capture: true, once: true});
            });
            const start = at(box, from), end = at(box, to);
            await native({op: 'down', ...start});
            const steps = from === to ? 0 : 12;
            for (let step = 1; step <= steps; step++) {
                await pause(16);
                await native({op: 'move', x: start.x + (end.x - start.x) * step / steps, y: start.y + (end.y - start.y) * step / steps});
            }
            await native({op: 'up', ...end});
            if (!await Promise.race([released, pause(2000)])) throw new Error('the page did not receive the input on ' + name(target));
            await frame();
        };
        const middle = [0.5, 0.5];
        const tap = target => press(target, middle, middle);
        const drag = (target, from, to) => press(target, from, to);
        const type = async (target, text) => {
            await tap(target);
            document.execCommand('selectAll');
            const changed = document.execCommand(text ? 'insertText' : 'delete', false, text);
            if (text && !changed) throw new Error(name(target) + ' takes no text');
            await frame();
        };
        const shot = label => native({op: 'shot', label: String(label ?? '')});
        try {
            const AsyncFunction = (async () => {}).constructor;
            const value = await new AsyncFunction('tap', 'drag', 'type', 'until', 'shot', source)(tap, drag, type, until, shot);
            return {value: JSON.stringify(value)?.slice(0, 1000)};
        } catch (error) {
            return {failure: String(error?.message ?? error)};
        }
        """
}
