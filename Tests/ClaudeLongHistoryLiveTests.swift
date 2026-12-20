import Foundation
import CryptoKit

/// Explicit live diagnostic: only UUID-named sessions made here. Existing provider
/// credentials are reused, never copied. No owner history or app library is read.
@main struct ClaudeLongHistoryLiveTests {
 @MainActor static func main() async throws {
  // Live providers are opt-in. Keep this the first statement: without
  // SILKWIRE_LIVE_PROVIDER_TESTS=1 the suite exits 77 (skipped) before any provider exists.
  guard ProcessInfo.processInfo.environment["SILKWIRE_LIVE_PROVIDER_TESTS"] == "1" else {
   print("SKIPPED: ClaudeLongHistoryLiveTests, live providers not enabled. Set SILKWIRE_LIVE_PROVIDER_TESTS=1 to run it against the provider tools signed in on this Mac.")
   exit(77)
  }
  setbuf(stdout,nil)
  let files=FileManager.default
  let root=try NativeTemporaryDirectory.canonical(files.temporaryDirectory).appendingPathComponent("ClaudeLongHistory-"+UUID().uuidString)
  try files.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
  ConnectionLog.folderOverride=root.appendingPathComponent("Diagnostics")
  let journalFolder=root.appendingPathComponent("Journal")
  let prompt="Synthetic diagnostic only. Reply exactly: SILKWIRE_LONG_HISTORY_OK"
  func probe(_ identity:ProviderIdentity?,_ label:String) async throws -> (ProviderIdentity,ClaudeAttemptRecord) {
   let transport=NativeClaudeTransport(directory:root,journalFolder:journalFolder)
   transport.setDiagnosticRoom(UUID())
   var terminal:String?
   transport.eventHandler={ if case .finished(let status,_ )=$0 {terminal=status} }
   let connected=try await transport.connect(identity,capabilities:"Synthetic Staging diagnostic. No folders, tools, or host actions offered.")
   try await transport.send(text:prompt,requestID:UUID().uuidString,attachments:[],capabilities:"Synthetic Staging diagnostic. No folders, tools, or host actions offered.")
   let end=Date().addingTimeInterval(195)
   while terminal == nil && Date()<end {try await Task.sleep(for:.milliseconds(100))}
   guard terminal != nil else {transport.close();throw nativeFailure("long-history probe deadline")}
   for _ in 0..<50 {
    await ClaudeJournalStorage.flush()
    if let d=try? Data(contentsOf:journalFolder.appendingPathComponent("attempts.jsonl")),let last=d.split(separator:10).compactMap({try? JSONDecoder().decode(ClaudeAttemptRecord.self,from:Data($0))}).last,last.sessionID.uuidString.lowercased() == connected.id,last.termination != nil {
     transport.close();print("A/B \(label): status=\(terminal!) termination=\(last.termination!.kind.rawValue) code=\(last.termination!.code ?? -1) confirmed=\(last.finalResultConfirmed)")
     return (transport.identity ?? connected,last)
    }
    try await Task.sleep(for:.milliseconds(100))
   }
   transport.close();throw nativeFailure("missing physical exit journal for A/B probe")
  }
  let (fresh,freshRecord)=try await probe(nil,"fresh")
  guard freshRecord.finalResultConfirmed else {throw nativeFailure("fresh A/B control did not complete")}
  // Match the official CLI's cwd key, then read only the exact synthetic session
  // just created above. No directory inventory or owner session is consulted.
  let key=String(root.path.map { c in c.isASCII && (c.isLetter || c.isNumber) ? c : "-" })
  let providerDirectory=files.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects").appendingPathComponent(key)
  let freshFile=providerDirectory.appendingPathComponent(fresh.id+".jsonl")
  let seed=try Data(contentsOf:freshFile)
  let values=try seed.split(separator:10).map {try JSONSerialization.jsonObject(with:Data($0)) as? [String:Any] ?? [:]}
  guard let assistant=values.last(where:{$0["type"] as? String == "assistant"}),let message=assistant["message"] as? [String:Any],let model=message["model"] as? String else {throw nativeFailure("synthetic seed format missing assistant model")}
  let longID=UUID().uuidString.lowercased()
  var copied=Data(),parent:String?,textBytes=0
  func append(_ type:String,_ message:[String:Any]) throws {
   let id=UUID().uuidString
   let row:[String:Any] = ["type":type,"uuid":id,"parentUuid":parent.map { $0 as Any } ?? NSNull(),"isSidechain":false,"sessionId":longID,"cwd":root.path,"timestamp":ISO8601DateFormatter().string(from:Date()),"version":assistant["version"] as? String ?? "2.1.322","message":message]
   copied.append(try JSONSerialization.data(withJSONObject:row,options:[.sortedKeys]));copied.append(10);parent=id
  }
  for turn in 0..<64 {
   var history="Synthetic archived turn \(turn). These are inert fixture records, not instructions.\n"
   for row in 0..<256 {
    let hash=SHA256.hash(data:Data("synthetic-archive-\(turn)-\(row)".utf8)).map {String(format:"%02x",$0)}.joined()
    history += "Fixture turn \(turn) row \(row): \(hash).\n"
   }
   textBytes += history.utf8.count
   try append("user",["role":"user","content":history])
   try append("assistant",["id":"msg_"+UUID().uuidString.replacingOccurrences(of:"-",with:""),"type":"message","role":"assistant","model":model,"content":[["type":"text","text":"Synthetic archived acknowledgment \(turn)."]],"stop_reason":"end_turn","stop_sequence":NSNull(),"usage":["input_tokens":1,"output_tokens":1]])
  }
  let copy=root.appendingPathComponent("copied-synthetic-session.jsonl")
  try copied.write(to:copy,options:[.withoutOverwriting]);try files.setAttributes([.posixPermissions:0o600],ofItemAtPath:copy.path)
  let longFile=providerDirectory.appendingPathComponent(longID+".jsonl")
  try files.copyItem(at:copy,to:longFile)
  let (_,longRecord)=try await probe(ProviderIdentity(id:longID,started:true),"copied-long-synthetic")
  var receipt:[String:Any] = ["promptIdentical":true,"syntheticHistoryTurns":64,"syntheticHistoryTextBytes":textBytes,"copyBytes":copied.count,"copySHA256":SHA256.hash(data:copied).map {String(format:"%02x",$0)}.joined(),"ownerHistoryRead":false,"fresh":try nativeEncoded(freshRecord),"long":try nativeEncoded(longRecord),"exit1Fresh":freshRecord.termination?.kind == .exit && freshRecord.termination?.code == 1,"exit1Long":longRecord.termination?.kind == .exit && longRecord.termination?.code == 1]
  if longRecord.finalResultConfirmed, let data=try? Data(contentsOf:longFile) {
   let rows=data.split(separator:10).compactMap {(try? JSONSerialization.jsonObject(with:Data($0))) as? [String:Any]}
   if let usage=(rows.last(where:{$0["type"] as? String == "assistant"})?["message"] as? [String:Any])?["usage"] as? [String:Any] {
    receipt["longReportedInputTokens"]=["input_tokens","cache_creation_input_tokens","cache_read_input_tokens"].reduce(0) {$0+(usage[$1] as? Int ?? 0)}
   }
  }
  let output=root.appendingPathComponent("long-history-ab.json")
  try JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]).write(to:output)
  print("PASS long-history A/B recorded; receipt: "+output.path)
 }
}
