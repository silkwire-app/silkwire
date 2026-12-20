import AppKit
import SwiftUI
import WebKit
import Foundation
// run-webkit: app-view

// Ariadne 2 (Dec 5): folder preview, with the real WebKit page, in the real room window. Like
// AriadneWebKitTests, Scripts/test.swift reports it UNAVAILABLE; the handoff's run-webkit.sh runs it
// in the test-only bundle app.silkwire.ariadne-webkit-test with a synthetic home:
//   bash run-webkit.sh <checkout> <new-log-folder> Tests/AriadneFolderWebKitTests.swift
//
// Every folder is made here, in the run's synthetic temp folder. The one website is a server this
// test runs on 127.0.0.1, and every page in the run carries a content rule list that blocks any
// other address (a decoy server on a second port proves the rules hold). Folder access is macOS's
// own (security-scoped bookmarks), counted.
//
// 1. A three.js-style project (import map, ES modules, a texture, a .glb model, JSON) renders,
//    turns with a mouse drag, and Reload shows a texture and a script edited on disk; the texture
//    is asked for with ?v=2.
// 2. A folder with no index.html shows a plain message.
// 3. Leaving the folder is refused, from the page and straight at the handler: ../, %2e%2e,
//    %252e%252e, absolute paths, symlinks to a file and a folder outside, a Finder alias. Nothing
//    outside is opened; the canary never appears.
// 4. Separation: the public page (browsing) can't fetch or open the folder's address; a website in a
//    frame inside the folder's page can't read it; the folder's page has its own website data. After
//    switching folders the old address fails. file:// is still refused.
// 5. Frame rate of a heavy scene with the drawer open beside a busy room.
// 6. Relaunch reopens the folder through its bookmark; a folder that's gone asks to be picked again.
//
// Round 2 (Codex: a hidden file was reachable through an ordinary-looking link):
// 3b. Names that look ordinary but lead to .env, into .git/ or to sub/.secret/ are refused from the
//     page (fetch, a module import, a frame) and straight at the handler; no hidden file is opened.
//     A Finder alias to an ordinary file in the folder is still refused.
// 2b. A folder chosen inside a hidden parent (…/x/.worktrees/y) opens and renders. Then a report,
//     not a check: what a short MP4 and MP3 in it do (Ariadne doesn't answer ranges).

private final class Box<T> { var value: T? }

@MainActor private final class FixtureTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-ariadne-folder-" + UUID().uuidString); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("synthetic") }
}

private final class FolderTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// A request handed straight to the folder handler, exactly as written (WebKit would tidy "../" first).
private final class RawTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var status: Int?
    var body = Data()
    var finished = false
    var failure: Error?
    init(_ url: URL, origin: String? = nil) {
        var request = URLRequest(url: url)
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        self.request = request
    }
    func didReceive(_ response: URLResponse) { status = (response as? HTTPURLResponse)?.statusCode }
    func didReceive(_ data: Data) { body.append(data) }
    func didFinish() { finished = true }
    func didFailWithError(_ error: Error) { failure = error }
    var done: Bool { finished || failure != nil }
}

/// A tiny HTTP/1.1 server on 127.0.0.1 for the one "website", each connection on its own thread.
private final class LoopbackSite: @unchecked Sendable {
    let port: UInt16
    private let socket: Int32
    private let pages: [String: (String, String)]
    private let lock = NSLock()
    private var count = 0
    /// Requests this server has had.
    var requests: Int { lock.lock(); defer { lock.unlock() }; return count }
    init(pages: [String: (type: String, body: String)]) throws {
        self.pages = pages.mapValues { ($0.type, $0.body) }
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard listener >= 0, bound == 0, listen(listener, 16) == 0 else { throw nativeFailure("loopback site couldn't listen") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) } }
        socket = listener; port = UInt16(bigEndian: address.sin_port)
        Thread { [self] in
            while true {
                let client = accept(self.socket, nil, nil)
                if client < 0 { return }
                Thread { [self] in self.serve(client) }.start()
            }
        }.start()
    }
    private func serve(_ client: Int32) {
        var request = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while !request.contains(Data("\r\n\r\n".utf8)), request.count < 65_536 {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            request.append(buffer, count: count)
        }
        let line = String(decoding: request.prefix { $0 != 13 }, as: UTF8.self)
        guard let path = line.split(separator: " ").dropFirst().first.map(String.init) else { close(client); return }
        lock.lock(); count += 1; lock.unlock()
        let (type, body) = pages[String(path.prefix { $0 != "?" && $0 != "#" })] ?? ("text/plain", "not here")
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\nCache-Control: no-store\r\nSet-Cookie: signed-in=yes; Path=/; Max-Age=86400\r\n\r\n"
        let all = Data(head.utf8) + bytes
        _ = all.withUnsafeBytes { write(client, $0.baseAddress, all.count) }
        close(client)
    }
}

@main struct AriadneFolderWebKitTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        guard Bundle.main.bundleIdentifier == "app.silkwire.ariadne-webkit-test" else {
            print("STOP: run this suite inside its test-only app bundle (run-webkit.sh). Nothing ran."); exit(2)
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        func pump(_ seconds: Double = 0.1) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                for window in NSApp.windows where window is FolderTestWindow { window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
            }
        }
        @discardableResult func wait(_ seconds: Double = 15, _ done: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done(), Date() < end { pump(0.05) }
            return done()
        }
        let files = FileManager.default
        let tmp = SilkwireTemporary.directory.resolvingSymlinksInPath()
        let shots = ProcessInfo.processInfo.environment["SILKWIRE_ARIADNE_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let shots { try files.createDirectory(at: shots, withIntermediateDirectories: true) }

        // MARK: The website (127.0.0.1)
        let site = try LoopbackSite(pages: [
            "/": ("text/html; charset=utf-8", "<!doctype html><title>Public Test Page</title><p>A website, served by the test on 127.0.0.1.</p>"),
            // Put in a frame inside the folder's page: tries to read the folder's address given after #.
            "/frame": ("text/html; charset=utf-8", """
                <!doctype html><title>frame</title><script>
                fetch(decodeURIComponent(location.hash.slice(1))).then(r => r.text()).then(t => parent.postMessage("read:" + t, "*"), e => parent.postMessage("error:" + e, "*"));
                </script>
                """),
        ])
        let web = "http://127.0.0.1:\(site.port)"
        print("    website: \(web)/")
        // Test only: every page in this run loads nothing but the website above and folder addresses.
        let decoy = try LoopbackSite(pages: ["/": ("text/plain", "decoy")])
        let rulesFolder = tmp.appendingPathComponent("Ariadne Rules \(UUID().uuidString.prefix(8))", isDirectory: true)
        try files.createDirectory(at: rulesFolder, withIntermediateDirectories: true)
        guard let ruleStore = WKContentRuleListStore(url: rulesFolder) else { throw nativeFailure("no rule store") }
        let rules = #"""
            [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
             {"trigger":{"url-filter":"^http://127\\.0\\.0\\.1:\#(site.port)/"},"action":{"type":"ignore-previous-rules"}},
             {"trigger":{"url-filter":"^ariadne-folder:"},"action":{"type":"ignore-previous-rules"}},
             {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]
            """#
        let compiled = Box<WKContentRuleList>(), compileDone = Box<Bool>()
        ruleStore.compileContentRuleList(forIdentifier: "ariadne-test-loopback-only", encodedContentRuleList: rules) { list, error in
            compiled.value = list; compileDone.value = true
            if let error { print("    rules didn't compile: \(error)") }
        }
        wait(20) { compileDone.value != nil }
        guard let loopbackOnly = compiled.value else { throw nativeFailure("the test's loopback-only rules didn't compile; nothing loaded") }

        // MARK: The folders
        let folders = tmp.appendingPathComponent("Ariadne Folders \(UUID().uuidString.prefix(8))", isDirectory: true)
        let scene = folders.appendingPathComponent("scene", isDirectory: true)
        let outside = folders.appendingPathComponent("outside", isDirectory: true)
        let noIndex = folders.appendingPathComponent("no-index", isDirectory: true)
        let second = folders.appendingPathComponent("second", isDirectory: true)
        let gone = folders.appendingPathComponent("gone soon", isDirectory: true)
        for dir in ["vendor", "lib", "assets"].map({ scene.appendingPathComponent($0) }) + [outside, noIndex, second, gone] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        func put(_ file: URL, _ text: String) throws { try Data(text.utf8).write(to: file) }
        let canary = "CANARY-\(UUID().uuidString)"
        try put(outside.appendingPathComponent("secret.txt"), canary)
        try put(noIndex.appendingPathComponent("readme.txt"), "This folder has no index.html.")
        try put(second.appendingPathComponent("index.html"), "<!doctype html><title>Second Folder</title><p>The second folder.</p>")
        try put(gone.appendingPathComponent("index.html"), "<!doctype html><title>Gone Soon</title>")
        try files.createSymbolicLink(atPath: scene.appendingPathComponent("link-file").path, withDestinationPath: "../outside/secret.txt")
        try files.createSymbolicLink(atPath: scene.appendingPathComponent("link-dir").path, withDestinationPath: outside.path)
        let aliasData = try outside.appendingPathComponent("secret.txt").bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(aliasData, to: scene.appendingPathComponent("alias-to-secret"))

        try put(scene.appendingPathComponent("index.html"), """
            <!doctype html><html><head><meta charset="utf-8"><title>Ariadne Scene (loading)</title>
            <script type="importmap">{"imports":{"mini3":"./vendor/mini3.js"}}</script>
            <style>html,body{margin:0;height:100%;background:#111;color:#ddd;font:13px -apple-system,sans-serif}#view{width:100%;height:80%;display:block}#links{padding:10px}a{color:#8cf;margin-right:18px}</style>
            </head><body><canvas id="view"></canvas>
            <div id="links"><a id="web" href="\(web)/">A website</a><a id="file" href="file:///etc/hosts">A local file</a></div>
            <script type="module" src="./main.js"></script></body></html>
            """)
        try put(scene.appendingPathComponent("vendor/mini3.js"), """
            export const version = "mini3-1";
            export function perspective(fovy, aspect, near, far) { const f = 1 / Math.tan(fovy / 2), nf = 1 / (near - far);
              return new Float32Array([f / aspect, 0, 0, 0, 0, f, 0, 0, 0, 0, (far + near) * nf, -1, 0, 0, 2 * far * near * nf, 0]); }
            export function multiply(a, b) { const o = new Float32Array(16);
              for (let i = 0; i < 4; i++) for (let j = 0; j < 4; j++) { let s = 0; for (let k = 0; k < 4; k++) s += a[k * 4 + j] * b[i * 4 + k]; o[i * 4 + j] = s; } return o; }
            export function rotationY(t) { const c = Math.cos(t), s = Math.sin(t); return new Float32Array([c, 0, -s, 0, 0, 1, 0, 0, s, 0, c, 0, 0, 0, 0, 1]); }
            export function rotationX(t) { const c = Math.cos(t), s = Math.sin(t); return new Float32Array([1, 0, 0, 0, 0, c, s, 0, 0, -s, c, 0, 0, 0, 0, 1]); }
            export function translation(x, y, z) { return new Float32Array([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, y, z, 1]); }
            export function program(gl, vs, fs) {
              const make = (type, text) => { const s = gl.createShader(type); gl.shaderSource(s, text); gl.compileShader(s);
                if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(s)); return s; };
              const p = gl.createProgram(); gl.attachShader(p, make(gl.VERTEX_SHADER, vs)); gl.attachShader(p, make(gl.FRAGMENT_SHADER, fs)); gl.linkProgram(p);
              if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(p)); return p; }
            export function loadImage(url) { return new Promise((res, rej) => { const i = new Image(); i.onload = () => res(i); i.onerror = () => rej(new Error("image " + url)); i.src = url; }); }
            """)
        try put(scene.appendingPathComponent("lib/gltf.js"), """
            export async function loadGLB(url) {
              const r = await fetch(url); if (!r.ok) throw new Error("glb " + r.status);
              const buf = await r.arrayBuffer(), dv = new DataView(buf);
              if (dv.getUint32(0, true) !== 0x46546C67 || dv.getUint32(4, true) !== 2) throw new Error("not a glTF 2 binary");
              const jsonLength = dv.getUint32(12, true);
              const json = JSON.parse(new TextDecoder().decode(new Uint8Array(buf, 20, jsonLength)));
              const bin = 20 + jsonLength + 8;
              const read = (index, Type, size) => { const a = json.accessors[index], v = json.bufferViews[a.bufferView];
                return new Type(buf, bin + (v.byteOffset || 0) + (a.byteOffset || 0), a.count * size); };
              const p = json.meshes[0].primitives[0];
              return { positions: read(p.attributes.POSITION, Float32Array, 3), uvs: read(p.attributes.TEXCOORD_0, Float32Array, 2), indices: read(p.indices, Uint16Array, 1) };
            }
            """)
        func writeSceneScript(version: Int, clear: String) throws {
            try put(scene.appendingPathComponent("lib/scene.js"), "export const SCRIPT_VERSION = \(version);\nexport const CLEAR = [\(clear)];\n")
        }
        try writeSceneScript(version: 1, clear: "0.06, 0.07, 0.12, 1")
        try put(scene.appendingPathComponent("assets/scene.json"), #"{"texture": "./assets/tex.png?v=2", "model": "./assets/cube.glb", "heavyInstances": 20000}"#)
        try put(scene.appendingPathComponent("main.js"), """
            import { version, perspective, multiply, rotationY, rotationX, translation, program, loadImage } from "mini3";
            import { loadGLB } from "./lib/gltf.js";
            import { SCRIPT_VERSION, CLEAR } from "./lib/scene.js";
            const state = window.__scene = { ready: false, version: SCRIPT_VERSION, lib: version, yaw: 0, renders: 0 };
            try {
              const config = await (await fetch("./assets/scene.json")).json();
              const heavy = new URLSearchParams(location.search).has("heavy");
              const [image, model] = await Promise.all([loadImage(config.texture), loadGLB(config.model)]);
              state.vertices = model.positions.length / 3; state.textureSize = image.naturalWidth;
              const canvas = document.getElementById("view"), dpr = window.devicePixelRatio || 1;
              canvas.width = Math.round(canvas.clientWidth * dpr); canvas.height = Math.round(canvas.clientHeight * dpr);
              const gl = canvas.getContext("webgl2", { preserveDrawingBuffer: true, antialias: false });
              const prog = program(gl, `#version 300 es
                in vec3 position; in vec2 uv; in vec3 offset; uniform mat4 mvp; out vec2 vuv;
                void main() { vuv = uv; gl_Position = mvp * vec4(position * offset.z + vec3(offset.xy, 0.0), 1.0); }`,
                `#version 300 es
                precision mediump float; in vec2 vuv; uniform sampler2D tex; out vec4 color;
                void main() { color = texture(tex, vuv); }`);
              gl.useProgram(prog);
              const buffer = (data, target = gl.ARRAY_BUFFER) => { const b = gl.createBuffer(); gl.bindBuffer(target, b); gl.bufferData(target, data, gl.STATIC_DRAW); return b; };
              const attribute = (name, data, size, divisor = 0) => { buffer(data); const at = gl.getAttribLocation(prog, name);
                gl.enableVertexAttribArray(at); gl.vertexAttribPointer(at, size, gl.FLOAT, false, 0, 0); gl.vertexAttribDivisor(at, divisor); };
              attribute("position", model.positions, 3); attribute("uv", model.uvs, 2);
              // One cube in the middle; the heavy scene adds a ring of small cubes around it.
              const count = heavy ? config.heavyInstances : 1, offsets = new Float32Array(count * 3);
              offsets.set([0, 0, 1]);
              for (let i = 1; i < count; i++) { const a = i * 2.399, r = 1.5 + (i % 97) / 97; offsets.set([Math.cos(a) * r, Math.sin(a) * r, 0.05], i * 3); }
              attribute("offset", offsets, 3, 1);
              buffer(model.indices, gl.ELEMENT_ARRAY_BUFFER);
              const tex = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D, tex);
              gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, image);
              gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
              gl.enable(gl.DEPTH_TEST);
              const mvpAt = gl.getUniformLocation(prog, "mvp");
              const render = () => {
                gl.viewport(0, 0, canvas.width, canvas.height);
                gl.clearColor(...CLEAR); gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
                const view = multiply(translation(0, 0, -4), multiply(rotationX(0.45), rotationY(state.yaw)));
                gl.uniformMatrix4fv(mvpAt, false, multiply(perspective(Math.PI / 4, canvas.width / canvas.height, 0.1, 100), view));
                gl.drawElementsInstanced(gl.TRIANGLES, model.indices.length, gl.UNSIGNED_SHORT, 0, count);
                state.renders++;
              };
              let from = null;
              canvas.addEventListener("pointerdown", e => { from = e.clientX; });
              addEventListener("pointermove", e => { if (from === null) return; state.yaw += (e.clientX - from) * 0.01; from = e.clientX; render(); });
              addEventListener("pointerup", () => { from = null; });
              state.pixel = (fx, fy) => { const p = new Uint8Array(4); gl.readPixels(Math.floor(canvas.width * fx), Math.floor(canvas.height * fy), 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, p); return Array.from(p); };
              state.texelRow = () => { const w = canvas.width, row = new Uint8Array(w * 4); gl.readPixels(0, Math.floor(canvas.height / 2), w, 1, gl.RGBA, gl.UNSIGNED_BYTE, row);
                const c = state.pixel(0.5, 0.5); let n = 0; for (let i = 0; i < w; i++) if (Math.abs(row[i * 4] - c[0]) < 8 && Math.abs(row[i * 4 + 1] - c[1]) < 8 && Math.abs(row[i * 4 + 2] - c[2]) < 8) n++; return n; };
              state.measure = ms => new Promise(done => { let frames = 0; const start = performance.now();
                const tick = () => { frames++; state.yaw += 0.01; render(); if (performance.now() - start < ms) requestAnimationFrame(tick); else done({ frames, ms: performance.now() - start }); };
                requestAnimationFrame(tick); setTimeout(() => done({ frames, ms: performance.now() - start, cut: true }), ms + 3000); });
              state.throughput = ms => new Promise(done => { const channel = new MessageChannel(); let renders = 0; const start = performance.now();
                channel.port1.onmessage = () => { state.yaw += 0.01; render(); state.pixel(0.5, 0.5); renders++;
                  if (performance.now() - start < ms) channel.port2.postMessage(0); else done({ renders, ms: performance.now() - start }); };
                channel.port2.postMessage(0); });
              render();
              state.instances = count; state.ready = true;
              document.title = "Ariadne Scene v" + SCRIPT_VERSION;
            } catch (e) { state.error = String(e && e.stack || e); document.title = "Ariadne Scene failed"; }
            """)
        func png(_ color: NSColor, size: Int = 64) throws -> Data {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            for x in 0..<size { for y in 0..<size { rep.setColor(color, atX: x, y: y) } }
            guard let data = rep.representation(using: .png, properties: [:]) else { throw nativeFailure("png") }
            return data
        }
        try png(NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1)).write(to: scene.appendingPathComponent("assets/tex.png"))
        // A cube as a glTF 2 binary: 24 corners (4 a face, each with its own texture corner), 36 indices.
        do {
            var positions: [Float] = [], uvs: [Float] = [], indices: [UInt16] = []
            let faces: [([Float], [Float], [Float])] = [([0, 0, 1], [1, 0, 0], [0, 1, 0]), ([0, 0, -1], [-1, 0, 0], [0, 1, 0]), ([1, 0, 0], [0, 0, -1], [0, 1, 0]),
                                                        ([-1, 0, 0], [0, 0, 1], [0, 1, 0]), ([0, 1, 0], [1, 0, 0], [0, 0, -1]), ([0, -1, 0], [1, 0, 0], [0, 0, 1])]
            for (n, u, v) in faces {
                let base = UInt16(positions.count / 3)
                for (su, sv) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                    for i in 0..<3 { positions.append(0.5 * n[i] + 0.5 * su * u[i] + 0.5 * sv * v[i]) }
                    uvs += [(su + 1) / 2, (sv + 1) / 2]
                }
                indices += [base, base + 1, base + 2, base, base + 2, base + 3]
            }
            var bin = Data()
            positions.withUnsafeBytes { bin.append(contentsOf: $0) }
            let uvOffset = bin.count
            uvs.withUnsafeBytes { bin.append(contentsOf: $0) }
            let indexOffset = bin.count
            indices.withUnsafeBytes { bin.append(contentsOf: $0) }
            while bin.count % 4 != 0 { bin.append(0) }
            let json = """
                {"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0}],
                "meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1},"indices":2}]}],
                "buffers":[{"byteLength":\(bin.count)}],
                "bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":\(uvOffset)},{"buffer":0,"byteOffset":\(uvOffset),"byteLength":\(indexOffset - uvOffset)},{"buffer":0,"byteOffset":\(indexOffset),"byteLength":\(indices.count * 2)}],
                "accessors":[{"bufferView":0,"componentType":5126,"count":24,"type":"VEC3","min":[-0.5,-0.5,-0.5],"max":[0.5,0.5,0.5]},
                {"bufferView":1,"componentType":5126,"count":24,"type":"VEC2"},{"bufferView":2,"componentType":5123,"count":36,"type":"SCALAR"}]}
                """
            var jsonData = Data(json.utf8)
            while jsonData.count % 4 != 0 { jsonData.append(0x20) }
            var glb = Data()
            func u32(_ value: Int) { var le = UInt32(value).littleEndian; glb.append(Data(bytes: &le, count: 4)) }
            u32(0x46546C67); u32(2); u32(12 + 8 + jsonData.count + 8 + bin.count)
            u32(jsonData.count); u32(0x4E4F534A); glb.append(jsonData)
            u32(bin.count); u32(0x004E4942); glb.append(bin)
            try glb.write(to: scene.appendingPathComponent("assets/cube.glb"))
        }
        // Round 2: hidden files that ordinary-looking names lead to, and a Finder alias to an ordinary file.
        let hiddenCanary = "HIDDEN-CANARY-\(UUID().uuidString)"
        for dir in [".git", "sub/.secret", "pub", "x\u{600}"] { try files.createDirectory(at: scene.appendingPathComponent(dir), withIntermediateDirectories: true) }
        try put(scene.appendingPathComponent(".env"), "SECRET=\(hiddenCanary)")
        try put(scene.appendingPathComponent(".git/HEAD"), "ref: refs/heads/\(hiddenCanary)")
        try put(scene.appendingPathComponent(".git/config"), "[remote \"origin\"]\n\turl = \(hiddenCanary)")
        try put(scene.appendingPathComponent(".git/settings.js"), "export const leaked = \"\(hiddenCanary)\";")
        try put(scene.appendingPathComponent("sub/.secret/file.txt"), hiddenCanary)
        try put(scene.appendingPathComponent("x\u{600}/.env"), "SECRET=\(hiddenCanary)")
        for (name, target) in [("config.js", ".env"), ("git-head.txt", ".git/HEAD"), ("repo", ".git"), ("settings.js", ".git/settings.js"),
                               ("notes.txt", "sub/.secret/file.txt"), ("sub/shown", ".secret"), ("pub/index.html", "../.env")] {
            try files.createSymbolicLink(atPath: scene.appendingPathComponent(name).path, withDestinationPath: target)
        }
        let mini3Alias = try scene.appendingPathComponent("vendor/mini3.js").bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(mini3Alias, to: scene.appendingPathComponent("alias-to-mini3.js"))
        let realScene = AriadneFolder.realPath(scene.path)!
        print("    folders: \(folders.path)")

        // MARK: The room window, with a busy room
        var project = Project(); project.name = "Silkwire"; project.participants = ["eve", "claude", "codex"]; project.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"
        for index in 0..<60 {
            let author = index % 2 == 0 ? "Jason" : "Claude"
            team.messages.append(Message(author: author, text: "Team room message \(index + 1). Enough words here to wrap onto a second line in a room this wide, so the room has real layout work to do.",
                                         state: author == "Jason" ? "sent" : "completed", createdAt: Date(timeIntervalSinceNow: Double(index - 300) * 60)))
        }
        var preferences = WorkspacePreferences()
        preferences.reduceMotion = true; preferences.backgroundRoom = false; preferences.grok.created = true
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team], projects: [project], preferences: preferences)
        workspace.environment = "staging"
        let library = tmp.appendingPathComponent("Library-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { _, _ in FixtureTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        guard store.storageError == nil else { throw nativeFailure("fixture library: \(store.storageError ?? "")") }
        let defaults = SilkwireDefaults.store
        for key in [Ariadne.widthKey, Ariadne.lastPageKey, AriadneFolder.bookmarkKey, AriadneFolder.nameKey] { defaults.removeObject(forKey: key) }
        defaults.set(SiloNavigator.encode(.init(openIDs: [team.id], focusedID: team.id)), forKey: "silo.deck.v1")
        defaults.set(600.0, forKey: "room.width.v1"); defaults.set(600.0, forKey: "silo.width")
        defaults.set(ThemeChoice.midnight.rawValue, forKey: ThemeChoice.storageKey)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        // Ariadne's pages: the real ones, as the app makes them, with hand-offs recorded.
        let browsingStore = WKWebsiteDataStore.nonPersistent()
        var openedOutside: [URL] = []
        var webPages: [AriadneWebPage] = [], folderPages: [AriadneWebPage] = []
        AriadneBrowser.testPageFactory = {
            let page = AriadneWebPage(dataStore: browsingStore); page.openOutside = { openedOutside.append($0) }
            page.webView.configuration.userContentController.add(loopbackOnly); webPages.append(page); return page
        }
        AriadneBrowser.testFolderPageFactory = { folder in
            let page = AriadneWebPage(dataStore: .nonPersistent(), folder: folder); page.openOutside = { openedOutside.append($0) }
            page.webView.configuration.userContentController.add(loopbackOnly); folderPages.append(page); return page
        }
        // macOS's own folder access, counted.
        var accessLog: [String] = []
        AriadneBrowser.testFolderAccess = AriadneFolderAccess(
            bookmark: { folder in accessLog.append("bookmark " + folder.lastPathComponent); return try AriadneFolderAccess.system.bookmark(folder) },
            open: { data in
                let opened = try AriadneFolderAccess.system.open(data)
                let name = opened.folder.lastPathComponent
                accessLog.append("open " + name)
                return (opened.folder, opened.stale, { opened.release(); accessLog.append("give back " + name) })
            })

        // The window records its drawers for tests only if this is on when it appears.
        AgentTestWorkbench.recording = true
        let host = NSHostingView(rootView: AnyView(ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .dark)))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: 2300, height: 1100)
        let window = FolderTestWindow(contentRect: host.bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.titlebarAppearsTransparent = true; window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFront(nil)
        for _ in 0..<6 { host.layoutSubtreeIfNeeded(); pump(0.3) }
        guard let browser = AriadneBrowser.lastMade else { throw nativeFailure("the window's Ariadne wasn't made") }
        guard let drawers = AgentTestWorkbench.library else { throw nativeFailure("the window's drawers weren't recorded") }
        browser.openOutside = { openedOutside.append($0) }
        drawers.setDrawer(.ariadne, open: true)
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); pump(0.3) }

        // The room window with the drawer, as a picture: the window, with WebKit's own picture of the page.
        func drawerPicture(_ name: String) {
            guard let shots, let page = browser.shownPage as? AriadneWebPage else { return }
            let snapshot = Box<NSImage>(), done = Box<Bool>()
            page.webView.takeSnapshot(with: nil) { image, _ in snapshot.value = image; done.value = true }
            wait(10) { done.value != nil }
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            let picture = NSImage(size: host.bounds.size)
            picture.lockFocus()
            rep.draw(in: host.bounds)
            if let image = snapshot.value {
                let frame = page.webView.convert(page.webView.bounds, to: host)
                image.draw(in: host.isFlipped ? NSRect(x: frame.minX, y: host.bounds.height - frame.maxY, width: frame.width, height: frame.height) : frame)
            }
            picture.unlockFocus()
            if let tiff = picture.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: shots.appendingPathComponent(name + ".png"))
            }
        }

        // The public page first, in the browsing page: it sets a sign-in cookie.
        _ = browser.go(web + "/")
        check(wait(20) { browser.state.title == "Public Test Page" && !browser.state.isLoading }, "the public test page loads in Ariadne's browsing page")
        guard let browsing = browser.page as? AriadneWebPage else { throw nativeFailure("no browsing page") }

        func js(_ page: AriadneWebPage, _ body: String, _ arguments: [String: Any] = [:], seconds: Double = 20) -> Any? {
            let answer = Box<Any>(), done = Box<Bool>()
            page.webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                switch result { case .success(let value): answer.value = value; case .failure(let error): answer.value = "JS error: \(error.localizedDescription)" }
                done.value = true
            }
            wait(seconds) { done.value != nil }
            return answer.value
        }
        func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? -1 }
        func records(since start: Int) -> ArraySlice<AriadneFolderHandler.Record> { AriadneFolderHandler.records.suffix(from: start) }
        func openedOutsideFolder(_ list: ArraySlice<AriadneFolderHandler.Record>, root: String) -> [String] {
            list.compactMap(\.opened).filter { !AriadneFolder.isInside($0, root: root) }
        }

        let decoyAnswer = js(browsing, "try { const r = await fetch(a); return 'status ' + r.status } catch (e) { return 'error ' + e }", ["a": "http://127.0.0.1:\(decoy.port)/"]) as? String ?? "no answer"
        check(decoyAnswer.hasPrefix("error") && decoy.requests == 0,
              "the test's guard holds: a page can't reach any address but the test website (a decoy server on another port had \(decoy.requests) requests)")

        // MARK: 1. The scene
        browser.pickFolder = { _, _ in scene }
        run(pump) { await browser.chooseFolder(window: window) }
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); pump(0.2) }
        guard let scenePage = folderPages.last, let sceneFolder = browser.folder else { throw nativeFailure("the folder didn't open") }
        let sceneLoaded = wait(30) { browser.state.title.hasPrefix("Ariadne Scene v") || browser.state.title == "Ariadne Scene failed" }
        let sceneError = js(scenePage, "return window.__scene && window.__scene.error || ''") as? String ?? "?"
        check(sceneLoaded && browser.state.title == "Ariadne Scene v1" && sceneError.isEmpty,
              "Open Folder shows the project's index.html, and its modules, JSON, texture and .glb load (title \"\(browser.state.title)\"\(sceneError.isEmpty ? "" : ", error \(sceneError)"))")
        check(accessLog == ["bookmark scene", "open scene"], "the folder's access comes from its security-scoped bookmark (\(accessLog))")
        check(browser.display(browser.state.url) == "scene/" && sceneFolder.owns(browser.state.url) && scenePage.webView.window === window,
              "the drawer shows the folder in the room window; the bar reads “scene/”")
        let served = AriadneFolderHandler.records.map { ($0.url.replacingOccurrences(of: sceneFolder.origin, with: ""), $0.answer) }
        let expected: [(String, String)] = [("/", "200 text/html"), ("/main.js", "200 text/javascript"), ("/vendor/mini3.js", "200 text/javascript"), ("/lib/gltf.js", "200 text/javascript"),
                                            ("/lib/scene.js", "200 text/javascript"), ("/assets/scene.json", "200 application/json"), ("/assets/tex.png?v=2", "200 image/png"), ("/assets/cube.glb", "200 model/gltf-binary")]
        let missing = expected.filter { want in !served.contains { $0.0 == want.0 && $0.1.hasPrefix(want.1) } }
        check(missing.isEmpty, "every file came through the folder handler with its type: modules as text/javascript, the .glb as model/gltf-binary, the ?v=2 texture as image/png (missing \(missing))")
        for record in AriadneFolderHandler.records { print("      served \(record.url.replacingOccurrences(of: sceneFolder.origin, with: "")) → \(record.answer)") }
        let facts = js(scenePage, "const s = window.__scene; return [s.version, s.vertices, s.textureSize, s.lib, s.renders]") as? [Any] ?? []
        check(facts.count == 5 && number(facts[0]) == 1 && number(facts[1]) == 24 && number(facts[2]) == 64 && facts[3] as? String == "mini3-1",
              "the import map's bare name, the modules, the 64×64 texture and the 24-corner .glb model all arrived (\(facts))")
        func pixel(_ fx: Double, _ fy: Double) -> [Int] { (js(scenePage, "return window.__scene.pixel(\(fx), \(fy))") as? [NSNumber] ?? []).map(\.intValue) }
        let middle = pixel(0.5, 0.5), corner = pixel(0.01, 0.01)
        check(middle == [255, 0, 0, 255], "WebGL draws the model with the texture: the middle of the scene is the texture's red (\(middle))")
        check(corner.count == 4 && abs(corner[0] - 15) <= 2 && abs(corner[2] - 31) <= 2, "the scene's corner is the script's background color (\(corner))")
        func snapshotMiddle() -> NSColor? {
            let image = Box<NSImage>(), done = Box<Bool>()
            scenePage.webView.takeSnapshot(with: nil) { picture, _ in image.value = picture; done.value = true }
            wait { done.value != nil }
            guard let picture = image.value, let tiff = picture.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
            return rep.colorAt(x: rep.pixelsWide / 2, y: Int(Double(rep.pixelsHigh) * 0.4))
        }
        if let color = snapshotMiddle()?.usingColorSpace(.deviceRGB) {
            check(color.redComponent > 0.8 && color.greenComponent < 0.2, "the drawer's picture of the page shows the red model (r \(String(format: "%.2f", color.redComponent)), g \(String(format: "%.2f", color.greenComponent)))")
        } else { check(false, "the drawer's picture of the page shows the red model") }

        // A mouse drag turns the model.
        let rowBefore = number(js(scenePage, "return window.__scene.texelRow()"))
        let yawBefore = number(js(scenePage, "return window.__scene.yaw"))
        let rendersBefore = number(js(scenePage, "return window.__scene.renders"))
        scenePage.webView.window?.makeFirstResponder(scenePage.webView)
        let view = scenePage.webView
        let start = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.height * 0.4), to: nil)
        func mouse(_ type: NSEvent.EventType, _ point: NSPoint) {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
            switch type { case .leftMouseDown: view.mouseDown(with: event); case .leftMouseDragged: view.mouseDragged(with: event); default: view.mouseUp(with: event) }
            pump(0.03)
        }
        mouse(.leftMouseDown, start)
        for step in 1...12 { mouse(.leftMouseDragged, NSPoint(x: start.x + CGFloat(step) * 10, y: start.y)) }
        mouse(.leftMouseUp, NSPoint(x: start.x + 120, y: start.y))
        wait(5) { number(js(scenePage, "return window.__scene.yaw")) > yawBefore + 0.5 }
        let yawAfter = number(js(scenePage, "return window.__scene.yaw")), rowAfter = number(js(scenePage, "return window.__scene.texelRow()"))
        let rendersAfter = number(js(scenePage, "return window.__scene.renders"))
        check(yawAfter - yawBefore > 0.8 && rendersAfter > rendersBefore && abs(rowAfter - rowBefore) > rowBefore * 0.08,
              "a mouse drag turns the model (turn \(String(format: "%.2f", yawBefore)) → \(String(format: "%.2f", yawAfter)), redraws \(Int(rendersBefore)) → \(Int(rendersAfter)), textured width across the middle \(Int(rowBefore)) → \(Int(rowAfter)) px)")
        drawerPicture("ariadne-folder-scene")

        // Edits on disk show on Reload: the texture (asked for with ?v=2), then the script.
        try png(NSColor(deviceRed: 0, green: 1, blue: 0, alpha: 1)).write(to: scene.appendingPathComponent("assets/tex.png"))
        let beforeReload = AriadneFolderHandler.records.count
        browser.reload()
        check(wait(30) { browser.state.title == "Ariadne Scene v1" && !browser.state.isLoading && (js(scenePage, "return !!(window.__scene && window.__scene.ready)") as? Bool) == true },
              "Reload loads the scene again")
        let green = pixel(0.5, 0.5)
        check(green == [0, 255, 0, 255], "after the texture is changed on disk, Reload shows the new one (middle \(green))")
        check(records(since: beforeReload).contains { $0.url.hasSuffix("/assets/tex.png?v=2") && $0.answer.hasPrefix("200") },
              "the texture was asked for again with ?v=2 and still found, not served from a cache")
        try writeSceneScript(version: 2, clear: "0.5, 0.25, 0.0, 1")
        browser.reload()
        check(wait(30) { browser.state.title == "Ariadne Scene v2" }, "after the script is changed on disk, Reload runs the new script (title \"\(browser.state.title)\")")
        let newCorner = pixel(0.01, 0.01)
        check(newCorner.count == 4 && abs(newCorner[0] - 128) <= 2 && abs(newCorner[1] - 64) <= 2, "the new script's background color shows (\(newCorner))")

        // MARK: 3. Leaving the folder is refused
        let attemptsStart = AriadneFolderHandler.records.count
        // The outside folder's path as it goes in an address: its space as %20, so each attempt
        // reaches the handler exactly as written here.
        let outsideInURL = String(outside.path.dropFirst()).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
        let attempts = ["../outside/secret.txt", "%2e%2e/outside/secret.txt", "%252e%252e/outside/secret.txt", "/%2e%2e/outside/secret.txt",
                        "\(sceneFolder.origin)//\(outsideInURL)/secret.txt", "\(sceneFolder.origin)/%2F\(outsideInURL.replacingOccurrences(of: "/", with: "%2F"))%2Fsecret.txt",
                        "link-file", "link-dir/secret.txt", "alias-to-secret", "../outside/", "file:///\(outsideInURL)/secret.txt"]
        for attempt in attempts {
            let result = js(scenePage, "try { const r = await fetch(a); const t = await r.text(); return (r.ok ? 'ok ' : 'status ') + r.status + ' ' + t.slice(0, 200) } catch (e) { return 'error ' + e }", ["a": attempt]) as? String ?? "no answer"
            check((result.hasPrefix("error") || result.hasPrefix("status 4")) && !result.contains(canary), "from the page, \(attempt) fails and reads nothing (\(result.prefix(60)))")
        }
        let rawRefusals = ["/../outside/secret.txt", "/%2e%2e/outside/secret.txt", "/%252e%252e/outside/secret.txt", "/lib/%2e%2e/%2e%2e/outside/secret.txt", "//\(outsideInURL)/secret.txt",
                           "/%2F\(outsideInURL.replacingOccurrences(of: "/", with: "%2F"))%2Fsecret.txt", "/link-file", "/link-dir/secret.txt", "/alias-to-secret", "/.hidden"]
        for raw in rawRefusals {
            guard let url = URL(string: sceneFolder.origin + raw), url.absoluteString == sceneFolder.origin + raw, let handler = scenePage.folderHandler else {
                check(false, "straight to the handler, \(raw) is refused (the address didn't stay exactly as written)"); continue
            }
            let task = RawTask(url)
            handler.webView(scenePage.webView, start: task)
            wait(5) { task.done }
            check((task.failure != nil || task.status == 404) && !String(decoding: task.body, as: UTF8.self).contains(canary),
                  "straight to the handler, exactly as written, \(raw) is refused and reads nothing (\(task.failure.map { "error: \($0.localizedDescription)" } ?? "status \(task.status ?? 0)"))")
        }
        let leaks = openedOutsideFolder(records(since: attemptsStart), root: realScene)
        check(leaks.isEmpty, "no file outside the folder was opened by any of those requests (\(leaks))")
        let siblingOpened = AriadneFolderHandler.records.compactMap(\.opened).filter { $0.contains("/outside/") }
        check(siblingOpened.isEmpty, "the sibling folder (with the canary) was never read")

        // MARK: 3b. Hidden files, by where the address leads (round 2)
        let hiddenStart = AriadneFolderHandler.records.count
        let hiddenAttempts = ["config.js", "git-head.txt", "repo/config", "repo/HEAD", "repo/", "repo", "settings.js", "notes.txt", "sub/shown/file.txt", "pub/",
                              "sub/.secret/file.txt", ".git/HEAD", "x%D8%80/.env", "alias-to-mini3.js"]
        for attempt in hiddenAttempts {
            let result = js(scenePage, "try { const r = await fetch(a); const t = await r.text(); return (r.ok ? 'ok ' : 'status ') + r.status + ' ' + t.slice(0, 200) } catch (e) { return 'error ' + e }", ["a": attempt]) as? String ?? "no answer"
            check(result.hasPrefix("error") && !result.contains(hiddenCanary), "from the page, \(attempt) fails and reads nothing (\(result.prefix(60)))")
        }
        let hiddenImport = js(scenePage, "try { const m = await import(a); return 'ok ' + JSON.stringify(m) } catch (e) { return 'error ' + e }", ["a": "./settings.js"]) as? String ?? "no answer"
        check(hiddenImport.hasPrefix("error") && !hiddenImport.contains(hiddenCanary), "a module import of settings.js (a link to .git/settings.js) fails and reads nothing (\(hiddenImport.prefix(60)))")
        let hiddenFrame = js(scenePage, """
            const f = document.createElement('iframe'); f.src = a; document.body.appendChild(f);
            await new Promise(done => { f.onload = done; setTimeout(done, 4000); });
            let text; try { text = f.contentDocument ? 'read: ' + f.contentDocument.documentElement.innerText : 'no document' } catch (e) { text = 'unreadable ' + e }
            f.remove(); return text
            """, ["a": "notes.txt"]) as? String ?? "no answer"
        check(!hiddenFrame.contains(hiddenCanary), "notes.txt (plain text, a link to sub/.secret/file.txt) opened in a frame, as a link would, shows nothing of it (\(hiddenFrame.prefix(60)))")
        for raw in ["/config.js", "/git-head.txt", "/repo/config", "/repo/", "/settings.js", "/notes.txt", "/sub/shown/file.txt", "/pub/", "/x%D8%80/.env", "/alias-to-mini3.js"] {
            guard let url = URL(string: sceneFolder.origin + raw), url.absoluteString == sceneFolder.origin + raw, let handler = scenePage.folderHandler else {
                check(false, "straight to the handler, \(raw) is refused (the address didn't stay exactly as written)"); continue
            }
            let task = RawTask(url)
            handler.webView(scenePage.webView, start: task)
            wait(5) { task.done }
            check(task.failure != nil && task.body.isEmpty,
                  "straight to the handler, exactly as written, \(raw) is refused and reads nothing (\(task.failure.map { "error: \($0.localizedDescription)" } ?? "status \(task.status ?? 0)"))")
        }
        let hiddenRecords = records(since: hiddenStart)
        for record in hiddenRecords { print("      asked \(record.url.replacingOccurrences(of: sceneFolder.origin, with: "")) → \(record.answer)") }
        let aliasRefused = hiddenRecords.contains { $0.url.hasSuffix("/alias-to-mini3.js") } && hiddenRecords.filter { $0.url.hasSuffix("/alias-to-mini3.js") }.allSatisfy { $0.answer == "refused: " + AriadneFolder.refusedOutside }
        check(aliasRefused, "a Finder alias to an ordinary file in the folder (vendor/mini3.js) is still refused, never followed")
        check(!hiddenRecords.isEmpty && hiddenRecords.allSatisfy { $0.answer.hasPrefix("refused") && $0.opened == nil },
              "every one of those requests was refused before any file was opened (\(hiddenRecords.count) requests; opened \(hiddenRecords.compactMap(\.opened)))")

        // MARK: 4. Separation
        // The public page, in the browsing page, can't reach the folder.
        let fromWeb = js(browsing, "try { const r = await fetch(a); return 'status ' + r.status } catch (e) { return 'error ' + e }", ["a": sceneFolder.origin + "/index.html"]) as? String ?? "no answer"
        let handledBefore = AriadneFolderHandler.records.count
        check(fromWeb.hasPrefix("error"), "the public test page can't fetch the folder's address (\(fromWeb))")
        let browsingURL = browsing.webView.url
        browsing.webView.load(URLRequest(url: sceneFolder.address))
        pump(1.5)
        check(browsing.webView.url == browsingURL && AriadneFolderHandler.records.count == handledBefore,
              "the browsing page can't open the folder's address either; the handler never heard of it")
        // A website in a frame inside the folder's page can't read it.
        let framed = js(scenePage, """
            return await new Promise(done => {
              addEventListener("message", e => done(String(e.data)), { once: true });
              const f = document.createElement("iframe"); f.src = frame + "#" + encodeURIComponent(target); document.body.appendChild(f);
              setTimeout(() => done("no answer"), 12000);
            })
            """, ["frame": web + "/frame", "target": sceneFolder.origin + "/assets/scene.json"], seconds: 20) as? String ?? "no answer"
        check(!framed.hasPrefix("read:") && !framed.contains("heavyInstances"), "a website in a frame inside the folder's page can't read the folder (\(framed.prefix(80)))")
        // The folder's page keeps its own website data.
        let cookieBox = Box<[HTTPCookie]>(), folderCookieBox = Box<[HTTPCookie]>()
        browsingStore.httpCookieStore.getAllCookies { cookieBox.value = $0 }
        scenePage.webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { folderCookieBox.value = $0 }
        wait(10) { cookieBox.value != nil && folderCookieBox.value != nil }
        let folderStore = scenePage.webView.configuration.websiteDataStore
        check(cookieBox.value?.contains { $0.name == "signed-in" } == true && folderCookieBox.value?.contains { $0.name == "signed-in" } == false
              && folderStore !== browsingStore && !folderStore.isPersistent,
              "the folder's page has its own website data, kept nowhere: the browsing page's sign-in cookie isn't in it")
        // A link to a website or a file from the folder's page.
        func click(_ id: String) {
            let rect = js(scenePage, "const r = document.getElementById(i).getBoundingClientRect(); return [r.left, r.top, r.width, r.height]", ["i": id]) as? [NSNumber] ?? []
            guard rect.count == 4 else { check(false, "found #\(id)"); return }
            let x = rect[0].doubleValue + rect[2].doubleValue / 2, y = rect[1].doubleValue + rect[3].doubleValue / 2
            let point = view.convert(NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y), to: nil)
            mouse(.leftMouseDown, point); mouse(.leftMouseUp, point)
        }
        let sceneURL = browser.state.url
        click("web"); pump(1.5)
        check(browser.state.url == sceneURL && browser.notice?.action == .openOutside(URL(string: web + "/")!) && openedOutside.isEmpty,
              "a link to a website in the folder's page waits for Open in Your Browser; the folder stays (\(browser.notice?.text ?? "no notice"))")
        browser.notice = nil
        click("file"); pump(1.5)
        check(browser.state.url == sceneURL && openedOutside.isEmpty, "a file:// link in the folder's page opens nothing")
        let siteRequests = site.requests
        check(!browser.go("file://\(outside.path)/secret.txt") && browser.notice?.text == Ariadne.refusedNotWeb && browser.folder === sceneFolder,
              "a typed file:// address is still refused, even with a space in its path, and the folder stays open")
        browser.notice = nil
        check(!browser.go(outside.path + "/secret.txt") && browser.notice?.text == Ariadne.refusedLocalPath && browser.folder === sceneFolder,
              "a typed path on this Mac is refused, never searched for, and the folder stays open")
        browser.notice = nil
        pump(0.5)
        check(browser.shownPage === scenePage && browsing.webView.url?.host == "127.0.0.1" && site.requests == siteRequests,
              "neither of those loaded anything")

        // MARK: 5. Frame rate: the heavy scene with the drawer open beside a busy room
        check(browser.go("scene/?heavy=1") && wait(30) { browser.state.title == "Ariadne Scene v2" && (js(scenePage, "return window.__scene.instances") as? NSNumber)?.intValue == 20_000 },
              "the heavy scene (20,000 cubes) loads from “scene/?heavy=1”")
        check(browser.display(browser.state.url) == "scene/?heavy=1", "the bar reads “scene/?heavy=1” (\(browser.display(browser.state.url)))")
        let visibility = js(scenePage, "return document.visibilityState") as? String ?? "?"
        let parked = js(scenePage, "return await window.__scene.measure(2000)", seconds: 10) as? [String: Any] ?? [:]
        print("    INFO frame rate isn't measurable in this harness: the test window is parked off every display (its screen: \(window.screen == nil ? "none" : "one"); the page says it is \(visibility)),"
              + " and WebKit runs animation frames only for a window on a display: \(Int(number(parked["frames"]))) requestAnimationFrame callbacks in \(Int(number(parked["ms"]))) ms.")
        // What can be measured: whole renders of the heavy scene, each read back from the GPU, one
        // after another as fast as the page goes, with the room idle and then busy.
        func throughput(busy: Bool) -> (rate: Double, renders: Int, ticks: Int) {
            let result = Box<Any>(), done = Box<Bool>()
            scenePage.webView.callAsyncJavaScript("return await window.__scene.throughput(3000)", arguments: [:], in: nil, in: .page) { r in
                if case .success(let v) = r { result.value = v }; done.value = true }
            var ticks = 0
            let messages = store.conversations.first?.messages.map(\.id) ?? []
            let roomID = store.conversations.first?.id
            let end = Date().addingTimeInterval(10)
            while done.value == nil, Date() < end {
                if busy, let roomID, !messages.isEmpty {
                    // A busy room: a message changes (read, unread) and the room lays out again, nonstop.
                    store.toggleRead(messages[ticks % messages.count], in: roomID)
                    ticks += 1
                }
                pump(0.016)
            }
            let answer = result.value as? [String: Any] ?? [:]
            let renders = Int(number(answer["renders"])), ms = number(answer["ms"])
            return (ms > 0 ? Double(renders) * 1000 / ms : 0, renders, ticks)
        }
        let idle = throughput(busy: false), busy = throughput(busy: true)
        print("    INFO heavy scene, 20,000 cubes, each render read back from the GPU: \(String(format: "%.0f", idle.rate)) renders/s with the room idle (\(idle.renders) in 3 s);"
              + " \(String(format: "%.0f", busy.rate)) renders/s while the room changed \(busy.ticks) times (\(busy.renders) in 3 s)")
        check(busy.renders > 0 && busy.rate >= 10 && busy.ticks >= 50,
              "the heavy scene keeps rendering with the drawer open beside a busy room (\(String(format: "%.0f", busy.rate)) renders/s busy, \(String(format: "%.0f", idle.rate)) idle; \(busy.ticks) room changes)")
        drawerPicture("ariadne-folder-heavy")

        // MARK: 2. A folder with no index.html; switching folders
        let sceneOrigin = sceneFolder.origin
        browser.pickFolder = { _, _ in noIndex }
        run(pump) { await browser.chooseFolder(window: window) }
        guard let noIndexPage = folderPages.last, noIndexPage !== scenePage, let noIndexFolder = browser.folder else { throw nativeFailure("no-index folder didn't open") }
        wait(15) { browser.state.title == "No index.html" && !browser.state.isLoading }
        let text = js(noIndexPage, "return document.body.innerText") as? String ?? ""
        check(text.contains("“no-index” has no index.html") && text.contains("Open Folder"), "a folder with no index.html shows a plain message, not a blank page (\(text.prefix(70)))")
        check(sceneFolder.closed && accessLog.suffix(3) == ["bookmark no-index", "give back scene", "open no-index"], "switching folders gives the first folder's access back (\(accessLog.suffix(3)))")
        drawerPicture("ariadne-folder-no-index")
        let oldFromNew = js(noIndexPage, "try { const r = await fetch(a); return 'status ' + r.status } catch (e) { return 'error ' + e }", ["a": sceneOrigin + "/index.html"]) as? String ?? "no answer"
        check(oldFromNew.hasPrefix("error"), "after switching, the old folder's address fails (\(oldFromNew))")
        if let oldHandler = scenePage.folderHandler, let oldURL = URL(string: sceneOrigin + "/index.html") {
            let task = RawTask(oldURL)
            oldHandler.webView(scenePage.webView, start: task)
            wait(5) { task.done }
            check(task.failure != nil && task.body.isEmpty, "the old folder's own handler refuses too, now the folder is closed")
        }
        let otherOrigin = RawTask(URL(string: noIndexFolder.origin + "/readme.txt")!, origin: web)
        noIndexPage.folderHandler?.webView(noIndexPage.webView, start: otherOrigin)
        wait(5) { otherOrigin.done }
        check(otherOrigin.failure != nil, "a request carrying a website's origin is refused by the folder handler")

        // MARK: 2b. A folder chosen inside a hidden parent (round 2), and media (a report)
        let worktree = folders.appendingPathComponent("Projects/x/.worktrees/y", isDirectory: true)
        try files.createDirectory(at: worktree.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: scene, to: worktree)
        try files.createDirectory(at: worktree.appendingPathComponent("media"), withIntermediateDirectories: true)
        // A 2-second 32×32 H.264 clip, as the web uses (moov first), and 2 seconds of silent MP3.
        guard let clip = Data(base64Encoded: clipMP4, options: .ignoreUnknownCharacters) else { throw nativeFailure("the clip's bytes") }
        try clip.write(to: worktree.appendingPathComponent("media/clip.mp4"))
        var silence = Data()
        for _ in 0..<80 { silence.append(contentsOf: [0xFF, 0xFB, 0x90, 0xC4]); silence.append(Data(count: 413)) }
        try silence.write(to: worktree.appendingPathComponent("media/tone.mp3"))
        let worktreeStart = AriadneFolderHandler.records.count, rangesStart = AriadneFolderHandler.ranges.count
        browser.pickFolder = { _, _ in worktree }
        run(pump) { await browser.chooseFolder(window: window) }
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); pump(0.2) }
        guard let worktreePage = folderPages.last, worktreePage !== noIndexPage, let worktreeFolder = browser.folder else { throw nativeFailure("the folder inside .worktrees didn't open") }
        let worktreeLoaded = wait(30) { browser.state.title == "Ariadne Scene v2" && (js(worktreePage, "return !!(window.__scene && window.__scene.ready)") as? Bool) == true }
        let worktreeMiddle = (js(worktreePage, "return window.__scene.pixel(0.5, 0.5)") as? [NSNumber] ?? []).map(\.intValue)
        check(worktreeLoaded && worktreeFolder.root.contains("/.worktrees/") && worktreeMiddle == [0, 255, 0, 255],
              "a folder chosen inside a hidden parent (…/x/.worktrees/y) opens and renders its scene (title \"\(browser.state.title)\", middle \(worktreeMiddle))")
        let worktreeServed = records(since: worktreeStart).map { ($0.url.replacingOccurrences(of: worktreeFolder.origin, with: ""), $0.answer, $0.opened) }
        let worktreeMissing = expected.filter { want in !worktreeServed.contains { $0.0 == want.0 && $0.1.hasPrefix(want.1) && ($0.2.map { AriadneFolder.isInside($0, root: worktreeFolder.root) } ?? false) } }
        check(worktreeMissing.isEmpty, "inside the hidden parent, its index.html, modules, JSON, ?v=2 texture and .glb all came through the handler, from that folder (missing \(worktreeMissing))")
        let worktreeHidden = js(worktreePage, "try { const r = await fetch('config.js'); return 'status ' + r.status } catch (e) { return 'error ' + e }") as? String ?? "?"
        check(worktreeHidden.hasPrefix("error"), "inside the hidden parent, a link to the folder's own .env is still refused (\(worktreeHidden))")
        // The report: each file straight from the folder, and the same bytes as a blob: address (which
        // WebKit answers ranges for), so a failure can be told from this harness's own limits. Muted.
        let media = js(worktreePage, """
            const probe = async (kind, src, label) => {
              const el = document.createElement(kind); const seen = [];
              for (const name of ['loadedmetadata', 'canplay', 'canplaythrough', 'playing', 'error', 'stalled']) el.addEventListener(name, () => { if (!seen.includes(name)) seen.push(name); });
              el.muted = true; el.preload = 'auto'; el.src = src; document.body.appendChild(el);
              await new Promise(done => setTimeout(done, 2000));
              let play;
              try { await Promise.race([el.play(), new Promise((_, fail) => setTimeout(() => fail(new Error('play() never settled in 3 s')), 3000))]); play = 'play() started' }
              catch (e) { play = 'play() failed: ' + e.name + ': ' + e.message }
              const start = el.currentTime; await new Promise(done => setTimeout(done, 1500)); const moved = el.currentTime - start;
              const out = label + ': ' + play + '; readyState ' + el.readyState + ', duration ' + el.duration + ', time moved ' + moved.toFixed(2) + ' s'
                + (el.error ? ', error ' + el.error.code + ' ' + (el.error.message || '') : '') + '; events ' + (seen.join(' ') || 'none');
              el.pause(); el.remove(); return out;
            };
            const blob = async path => URL.createObjectURL(await (await fetch(path)).blob());
            const ranged = await fetch('media/clip.mp4', { headers: { Range: 'bytes=0-99' } });
            return ['fetch of media/clip.mp4 with Range bytes=0-99: status ' + ranged.status + ', ' + (await ranged.arrayBuffer()).byteLength + ' bytes',
                    await probe('video', 'media/clip.mp4', 'MP4 from the folder'), await probe('audio', 'media/tone.mp3', 'MP3 from the folder'),
                    await probe('video', await blob('media/clip.mp4'), 'MP4 as a blob'), await probe('audio', await blob('media/tone.mp3'), 'MP3 as a blob')];
            """, seconds: 60) as? [String] ?? ["no answer"]
        for line in media { print("    INFO media: " + line) }
        let mediaAsks = AriadneFolderHandler.ranges.suffix(from: rangesStart).filter { $0.url.contains("/media/") }
        print("    INFO media requests to the handler: " + mediaAsks.map { "\(($0.url as NSString).lastPathComponent) (Range: \($0.range ?? "none"))" }.joined(separator: ", "))
        print("    INFO media answers: " + records(since: worktreeStart).filter { $0.url.contains("/media/") }.map { "\(($0.url as NSString).lastPathComponent) \($0.answer)" }.joined(separator: ", "))
        drawerPicture("ariadne-folder-worktree")

        // MARK: 6. Relaunch, and a folder that's gone
        browser.pickFolder = { _, _ in second }
        run(pump) { await browser.chooseFolder(window: window) }
        wait(15) { browser.state.title == "Second Folder" }
        let relaunched = AriadneBrowser(defaults: defaults)
        relaunched.openOutside = { openedOutside.append($0) }
        relaunched.drawerOpened()
        check(relaunched.folder?.name == "second" && accessLog.last == "open second", "a relaunch reopens the folder through its bookmark (\(accessLog.suffix(2)))")
        relaunched.closeFolder()
        browser.pickFolder = { _, _ in gone }
        run(pump) { await browser.chooseFolder(window: window) }
        wait(15) { browser.state.title == "Gone Soon" }
        guard let gonePage = folderPages.last else { throw nativeFailure("no page for the folder") }
        try files.removeItem(at: gone)
        let afterGone = AriadneBrowser(defaults: defaults)
        afterGone.drawerOpened()
        check(afterGone.folder == nil && afterGone.notice?.action == .pickFolder, "when the folder is gone, a relaunch asks Jason to pick it again (\(afterGone.notice?.text ?? "no notice"))")
        let goneNow = js(gonePage, "try { const r = await fetch('./index.html'); return 'status ' + r.status } catch (e) { return 'error ' + e }") as? String ?? "?"
        wait(5) { browser.folder == nil }
        check(goneNow.hasPrefix("error") && browser.folder == nil && browser.notice?.action == .pickFolder && accessLog.last == "give back gone soon",
              "when the open folder is deleted, its page reads nothing more, its access is given back and Jason is asked to pick it again (\(goneNow); \(browser.notice?.text ?? "no notice"))")
        browser.notice = nil

        browser.closeFolder()
        pump(0.5)
        let opens = accessLog.filter { $0.hasPrefix("open ") }.count, gives = accessLog.filter { $0.hasPrefix("give back ") }.count
        check(browser.folder == nil && opens == gives && defaults.data(forKey: AriadneFolder.bookmarkKey) == nil,
              "Close Folder: every folder access opened was given back (\(opens) opened, \(gives) given back), and no bookmark is kept")
        wait(10) { browser.state.title == "Public Test Page" && !browser.state.isLoading }
        check(browser.shownPage === browsing && browser.state.title == "Public Test Page", "the browsing page comes back where it was (\(browser.state.title))")
        let chosenRoots = [realScene, worktreeFolder.root]
        let hiddenEver = AriadneFolderHandler.records.compactMap(\.opened).filter { path in chosenRoots.contains { AriadneFolder.isInside(path, root: $0) && AriadneFolder.hasHiddenName(path, below: $0) } }
        check(hiddenEver.isEmpty, "in the whole run, no hidden file below a chosen folder was opened (\(hiddenEver))")
        check(decoy.requests == 0, "nothing in the run reached past the test website (decoy requests \(decoy.requests))")
        check(openedOutside.isEmpty, "nothing was handed outside the test")

        drawers.setDrawer(.ariadne, open: false); pump(0.3)
        window.orderOut(nil)
        try? files.removeItem(at: folders)
        print("\(checks - failures)/\(checks) checks passed")
        exit(failures > 0 ? 1 : 0)

    }
}

/// Runs an async step to its end while the run loop keeps going.
@MainActor private func run(_ pump: (Double) -> Void, _ work: @escaping @MainActor () async -> Void) {
    let finished = Box<Bool>()
    Task { @MainActor in await work(); finished.value = true }
    let end = Date().addingTimeInterval(15)
    while finished.value == nil, Date() < end { pump(0.05) }
}

/// A 2-second, 32×32 H.264 clip with its index first, as web pages serve them (made once with ffmpeg:
/// libx264, Main profile, -movflags +faststart, no metadata). For the media report only.
private let clipMP4 = """
AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAOxbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAB9AAAQAAAQAA
AAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAA
AwB0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAB9AAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAA
AAAAAAAAAAAAAABAAAAAACAAAAAgAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAfQAAAIAAABAAAAAAJ4bWRpYQAAACBtZGhk
AAAAAAAAAAAAAAAAAAAoAAAAUABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAACI21p
bmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAeNzdGJsAAAAu3N0c2QA
AAAAAAAAAQAAAKthdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAACAAIABIAAAASAAAAAAAAAABDExhdmMgbGlieDI2NAAAAAAA
AAAAAAAAAAAAAAAAAAAAGP//AAAAMWF2Y0MBTUAK/+EAGGdNQAq5AiS2AiAAAAMAIAAAAwKB4kSwjAEABmjoQ48TIAAAABBwYXNw
AAAAAQAAAAEAAAAUYnRydAAAAAAAAA/AAAAAAAAAABhzdHRzAAAAAAAAAAEAAAAUAAAEAAAAABRzdHNzAAAAAAAAAAEAAAABAAAA
YGN0dHMAAAAAAAAACgAAAAEAAAgAAAAAAQAAKAAAAAABAAAQAAAAAAMAAAAAAAAABAAABAAAAAABAAAoAAAAAAEAABAAAAAAAwAA
AAAAAAAEAAAEAAAAAAEAAAgAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAAUAAAAAQAAAGRzdHN6AAAAAAAAAAAAAAAUAAAC1gAAAA8A
AAAOAAAADgAAAA4AAAAOAAAADgAAAA4AAAAOAAAADgAAABUAAAAOAAAADgAAAA4AAAAOAAAADgAAAA4AAAAOAAAADgAAABYAAAAU
c3RjbwAAAAAAAAABAAAD4QAAAD11ZHRhAAAANW1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAG1kaXJhcHBsAAAAAAAAAAAAAAAACGls
c3QAAAAIZnJlZQAAA/htZGF0AAACsgYF//+u3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NSByMzIyMiBiMzU2MDVhIC0g
SC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyNSAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQu
aHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTE2IGRlYmxvY2s9MTotMzotMyBhbmFseXNlPTB4MToweDEzMSBtZT11bWggc3Vi
bWU9MTAgcHN5PTEgcHN5X3JkPTIuMDA6MC43MCBtaXhlZF9yZWY9MSBtZV9yYW5nZT0yNCBjaHJvbWFfbWU9MSB0cmVsbGlzPTIg
OHg4ZGN0PTAgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9LTQgdGhyZWFkcz0xIGxv
b2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21w
YXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9OCBiX3B5cmFtaWQ9MiBiX2FkYXB0PTIgYl9iaWFzPTAgZGlyZWN0PTMg
d2VpZ2h0Yj0xIG9wZW5fZ29wPTAgd2VpZ2h0cD0yIGtleWludD0yNTAga2V5aW50X21pbj0xMCBzY2VuZWN1dD00MCBpbnRyYV9y
ZWZyZXNoPTAgcmNfbG9va2FoZWFkPTYwIHJjPWNyZiBtYnRyZWU9MSBjcmY9MjMuMCBxY29tcD0wLjYwIHFwbWluPTAgcXBtYXg9
NjkgcXBzdGVwPTQgaXBfcmF0aW89MS40MCBhcT0xOjEuMjAAgAAAABxliIEAArnP/uzPfgU1dOwvyzSHU+Xp143uhD/5AAAAC0Ga
CS2IKZz//tbgAAAACkGeEIcQTzn/KWEAAAAKAZ4YJoghnP81IAAAAAoBnhhGiCGc/zUhAAAACgGeGGaIIZz/NSEAAAAKAZ4YrUgh
nP81IQAAAAoBnhjNSCGc/zUhAAAACgGeGO1IIZz/NSAAAAAKAZ4ZDUghnP81IAAAABFBmhpJNQIC0TKYEEc5//61wQAAAApBniGl
xBPOfylgAAAACgGeKUWiCGc/NSAAAAAKAZ4pZaIIZz81IQAAAAoBnimFoghnPzUhAAAACgGeKcySCGc/NSEAAAAKAZ4p7JIIZz81
IAAAAAoBnioMkghnPzUgAAAACgGeKiySCGc/NSEAAAASQZoqabUCAtrRMpgBBDOf/quA
"""
