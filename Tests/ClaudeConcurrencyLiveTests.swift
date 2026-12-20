import Foundation

@MainActor final class ProbeRoom {
 let id=UUID().uuidString.lowercased()
 var room: NativeRoom!
 var events:[[String:Any]]=[]
 var processSessions:Set<String>=[]
 init(root:URL) {
  let env=WorkspaceEnvironment(staging:true,library:root)
  room=NativeRoom(emit:{ [weak self] event in self?.events.append(event) },factory:{ _,_ in NativeClaudeTransport(directory:root.appendingPathComponent("Provider Processes/Claude")) },trustedSandbox:env)
 }
 func connect() async throws {
  await room.dispatch(["action":"connect","conversationID":id,"participants":["claude"]])
  guard events.contains(where:{$0["state"] as? String == "connected"}) else {throw nativeFailure("connect failed")}
 }
 func send(_ label:String) async throws -> String {
  let request=UUID().uuidString.lowercased()
  await room.dispatch(["action":"send","requestId":request,"text":"Synthetic diagnostic only. Reply exactly: SILKWIRE_NATIVE_PROBE_OK","targets":["claude"]])
  print("DISPATCH \(label) room=\(id) request=\(request) UTC=\(ISO8601DateFormatter().string(from:Date()))")
  return request
 }
 func wait(_ req:String) async throws {
  for _ in 0..<1900 {
   if events.contains(where:{$0["requestId"] as? String == req && $0["type"] as? String == "settled"}) {break}
   try await Task.sleep(for:.milliseconds(100))
  }
  let terminal=events.last(where:{$0["requestId"] as? String == req && $0["type"] as? String == "finished"})
  guard terminal?["status"] as? String == "completed" else {throw nativeFailure("unconfirmed request \(req): \(terminal?["message"] ?? "no terminal")")}
  guard events.contains(where:{$0["requestId"] as? String == req && $0["type"] as? String == "replace" && ($0["text"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines) == "SILKWIRE_NATIVE_PROBE_OK"}) else {throw nativeFailure("missing exact synthetic result")}
  print("PASS native room \(id) request \(req) completed with exact final response")
 }
}
@main struct ClaudeConcurrencyLiveTests {
 @MainActor static func main() async throws {
  // Live providers are opt-in. Keep this the first statement: without
  // SILKWIRE_LIVE_PROVIDER_TESTS=1 the suite exits 77 (skipped) before any provider exists.
  guard ProcessInfo.processInfo.environment["SILKWIRE_LIVE_PROVIDER_TESTS"] == "1" else {
   print("SKIPPED: ClaudeConcurrencyLiveTests, live providers not enabled. Set SILKWIRE_LIVE_PROVIDER_TESTS=1 to run it against the provider tools signed in on this Mac.")
   exit(77)
  }
  setbuf(stdout,nil)
  let root=FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ClaudeConcurrency-"+UUID().uuidString)
  try FileManager.default.createDirectory(at:root.appendingPathComponent("Provider Processes/Claude"),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
  ConnectionLog.folderOverride=root.appendingPathComponent("Diagnostics")
  print("Private Staging-style fixture: \(root.path)")
  let a=ProbeRoom(root:root);try await a.connect()
  for round in 1...2 { let req=try await a.send("one-room-\(round)");try await a.wait(req) }
  let b=ProbeRoom(root:root);try await b.connect()
  for round in 1...3 {
   let ra=try await a.send("two-room-A-\(round)");let rb=try await b.send("two-room-B-\(round)")
   try await a.wait(ra);try await b.wait(rb)
  }
  let c=ProbeRoom(root:root);try await c.connect()
  let ra=try await a.send("three-room-A"),rb=try await b.send("three-room-B"),rc=try await c.send("three-room-C")
  try await a.wait(ra);try await b.wait(rb);try await c.wait(rc)
  a.room.close();b.room.close();c.room.close()
  print("PASS 11 live NativeRoom/NativeClaudeTransport dispatches: 2 single, 6 double, 3 triple; no application source changes")
 }
}
