import Foundation
import Darwin

@main struct ClaudeAttemptJournalTests {
 static let secret = "PRIVATE_CONVERSATION_CANARY_DO_NOT_PERSIST"
 static func json(_ v:[String:Any]) { let d=try! JSONSerialization.data(withJSONObject:v); print(String(decoding:d,as:UTF8.self));fflush(stdout) }
 static func fixture() {
  if CommandLine.arguments.contains("auth") { json(["loggedIn":true,"authMethod":"claude.ai"]);return }
  let args=CommandLine.arguments, index=args.firstIndex(of:"--resume") ?? args.firstIndex(of:"--session-id")!
  let sid=args[index+1], mode=(try? String(contentsOfFile:"mode",encoding:.utf8)) ?? "success"
  _=readLine()
  json(["type":"system","subtype":"init","session_id":sid,"tools":[]])
  if mode == "stop" || mode == "close" || mode == "timeout" {
   if mode == "close" { signal(SIGTERM,SIG_IGN) }
   while true { usleep(100_000) }
  }
  if mode == "signal" { raise(SIGTERM);return }
  if mode == "exit143" { exit(143) }
  let error:[String:Any] = ["error":["type": mode == "known" ? "rate_limit_error" : secret,"code":secret,"message":secret],"message":secret]
  if mode == "known" || mode == "unknown" {
   var d=try! JSONSerialization.data(withJSONObject:error);d.append(10)
   let cut=d.count/2
   FileHandle.standardError.write(d.prefix(cut));usleep(10_000);FileHandle.standardError.write(d.suffix(from:cut))
   FileHandle.standardError.write(Data((secret+"\n").utf8))
   json(["type":"result","subtype":mode == "known" ? "error_during_execution" : secret,"is_error":true,"errors":[secret],"result":secret]);exit(1)
  }
  json(["type":"stream_event","event":["delta":["type":"text_delta","text":secret]]])
  json(["type":"result","subtype":"success","is_error":false,"result":secret])
 }
 @MainActor static func main() async throws {
  setbuf(stdout,nil)
  if CommandLine.arguments.contains("auth") || CommandLine.arguments.contains("-p") { fixture();return }
  let root=try NativeTemporaryDirectory.canonical(FileManager.default.temporaryDirectory).appendingPathComponent("ClaudeJournal-"+UUID().uuidString)
  try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
  ConnectionLog.folderOverride=root.appendingPathComponent("connection-log")
  let executable=URL(fileURLWithPath:CommandLine.arguments[0]).standardizedFileURL.path
  func check(_ b:Bool,_ s:String) throws { guard b else {throw nativeFailure(s)}; print("PASS "+s) }
  func wait(_ condition:()->Bool,seconds:Double=12) async throws {
   let end=Date().addingTimeInterval(seconds)
   while !condition() { guard Date()<end else {throw nativeFailure("fixture deadline")};try await Task.sleep(for:.milliseconds(10)) }
  }
  for mode in ["success","known","unknown","signal","exit143","stop","close","timeout"] {
   let dir=root.appendingPathComponent(mode),folder=dir.appendingPathComponent("journal")
   try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
   try mode.write(to:dir.appendingPathComponent("mode"),atomically:true,encoding:.utf8)
   // limits-1: the reply timer is 20 min without progress / 60 min; "timeout" scales it down.
   var transport:NativeClaudeTransport?=mode == "timeout" ? NativeClaudeTransport(directory:dir,executable:executable,journalFolder:folder,replyIdleLimit:1,replyHardLimit:3,replyCheckInterval:0.05) : NativeClaudeTransport(directory:dir,executable:executable,journalFolder:folder)
   let room=UUID(),request=UUID();transport!.setDiagnosticRoom(room)
   var terminal:String?, initialized=false
   transport!.eventHandler={ event in
    if case .finished(let status,_)=event {terminal=status}
    if case .providerFailure = event {terminal="failed"}
    if case .disconnected = event {terminal="failed"}
    if case .activity(let text)=event,text == "Claude is replying." {initialized=true}
   }
   let identity=try await transport!.connect(nil,capabilities:"")
   try await transport!.send(text:secret,requestID:request.uuidString,attachments:[],capabilities:secret)
   if mode == "stop" || mode == "close" { try await wait { initialized };if mode == "stop" {try await transport!.stop()} else {transport!.close();transport=nil} }
   if mode != "close" {try await wait({terminal != nil},seconds:12)}
   // Physical termination must still be captured after logical close/deallocation.
   var records:[ClaudeAttemptRecord]=[]
   try await wait({
    let d=(try? Data(contentsOf:folder.appendingPathComponent("attempts.jsonl"))) ?? Data()
    records=d.split(separator:10).compactMap { try? JSONDecoder().decode(ClaudeAttemptRecord.self,from:Data($0)) }
    return records.last?.termination != nil
   })
   await ClaudeJournalStorage.flush()
   let raw=try Data(contentsOf:folder.appendingPathComponent("attempts.jsonl"))
   records=try raw.split(separator:10).map {try JSONDecoder().decode(ClaudeAttemptRecord.self,from:Data($0))}
   let last=records.last!
   try check(!String(decoding:raw,as:UTF8.self).contains(secret),"\(mode): no prompt, reply, stderr, result error, or capability canary persisted")
   try check(last.roomID == room && last.requestID == request && last.sessionID.uuidString.lowercased() == identity.id && last.pid != nil && last.mode == "fresh" && last.startedUTC.hasSuffix("Z") && last.endedUTC?.hasSuffix("Z") == true,"\(mode): correlation, PID, mode and UTC endpoints")
   if mode == "success" { try check(last.finalResultConfirmed && last.termination?.kind == .exit && last.termination?.code == 0,"successful result confirmed only after exit") }
   else {try check(!last.finalResultConfirmed,"\(mode): uncertain results never confirmed")}
   if mode == "known" { try check(last.diagnostics.contains { $0.field == "error.type" && $0.code == "rate_limit_error" } && last.diagnostics.contains { $0.field == "result.subtype" && $0.code == "error_during_execution" },"allowlisted exact fields retained; arbitrary message and code dropped") }
   if mode == "unknown" {try check(last.diagnostics.allSatisfy {$0.code == nil && $0.field == nil},"unknown errors retain classifications only")}
   if mode == "signal" {try check(last.termination?.kind == .signal && last.termination?.code == 15,"actual signal distinguished")}
   if mode == "exit143" {try check(last.termination?.kind == .exit && last.termination?.code == 143,"ordinary exit 143 distinguished from signal 15")}
   if mode == "stop" {try check(last.reasons.contains(.userStop),"explicit stop reason")}
   if mode == "close" {try check(last.reasons.contains(.closed) && last.termination?.kind == .signal,"close retained through deallocation and forced physical exit")}
   if mode == "timeout" {try check(last.reasons.contains(.timeout),"reply-timer (no progress) reason retained through physical exit")}
   transport?.close()
  }
  // Refusing a foreign foreground transport must not rebind its journal room.
  do {
   let dir=root.appendingPathComponent("foreign"),folder=dir.appendingPathComponent("journal")
   try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
   let foreground=NativeClaudeTransport(directory:dir,executable:executable,journalFolder:folder)
   let foregroundRoom=UUID();foreground.setDiagnosticRoom(foregroundRoom)
   _=try await foreground.connect(nil,capabilities:"")
   let scope=BackgroundWorkScope(projectID:UUID(),conversationID:UUID(),workspaceID:UUID(),agentID:"claude",sourceRevision:String(repeating:"b",count:40))
   let item=BackgroundWorkItem(id:UUID(),scope:scope,sessionID:UUID(),title:"Synthetic journal ownership check",limits:BackgroundWorkLimits(totalSteps:1,stepsPerSlice:1))
   let adapter=try BackgroundAgentSession(item:item,factory:{_,_ in foreground},prepare:{_,_ in .init(prompt:"Synthetic background check",capabilities:"")},handle:{_,_ in .outcome(.completed(checkpoint:"fixture",summary:"fixture"))})
   var running=item;running.state = .running;running.attempts=1;running.pendingStepID=UUID()
   var refused=false
   do {_=try await adapter.execute(BackgroundWorkContext(item:running,stepID:running.pendingStepID!,mayPerformOperation:{true}))} catch {refused=true}
   try check(refused,"background rejects a foreground-owned native transport")
   var terminal=false;foreground.eventHandler={if case .finished=$0 {terminal=true}}
   try await foreground.send(text:secret,requestID:UUID().uuidString,attachments:[],capabilities:"")
   try await wait {terminal};await ClaudeJournalStorage.flush()
   let data=try Data(contentsOf:folder.appendingPathComponent("attempts.jsonl"))
   let records=try data.split(separator:10).map {try JSONDecoder().decode(ClaudeAttemptRecord.self,from:Data($0))}
   try check(records.last?.roomID == foregroundRoom && records.last?.finalResultConfirmed == true,"rejected background factory preserves foreground room attribution and connection")
   foreground.close()
  }
  let appendFolder=root.appendingPathComponent("append-in-place")
  let appendJournal=ClaudeAttemptJournal(roomID:UUID(),requestID:UUID().uuidString,identity:ProviderIdentity(id:UUID().uuidString,started:false),folder:appendFolder)
  await ClaudeJournalStorage.flush()
  let appendFile=appendFolder.appendingPathComponent("attempts.jsonl")
  let prefix=try Data(contentsOf:appendFile)
  let inode=(try FileManager.default.attributesOfItem(atPath:appendFile.path))[.systemFileNumber] as! NSNumber
  appendJournal.phase(.initialized);appendJournal.phase(.streaming)
  await ClaudeJournalStorage.flush()
  let appended=try Data(contentsOf:appendFile)
  let afterInode=(try FileManager.default.attributesOfItem(atPath:appendFile.path))[.systemFileNumber] as? NSNumber
  try check(appended.starts(with:prefix) && appended.split(separator:10).count == 3 && afterInode == inode,"events append exactly one complete line and preserve the inode below the cap")
  let partial=try FileHandle(forWritingTo:appendFile);try partial.seekToEnd();try partial.write(contentsOf:Data("{torn-private-error".utf8));try partial.close()
  appendJournal.phase(.result);await ClaudeJournalStorage.flush()
  let recovered=try Data(contentsOf:appendFile)
  try check(!String(decoding:recovered,as:UTF8.self).contains("torn-private-error") && recovered.split(separator:10).count == 4,"next append removes only a crashed partial final line")
  for line in recovered.split(separator:10) {_=try JSONDecoder().decode(ClaudeAttemptRecord.self,from:Data(line))}
  let folder=root.appendingPathComponent("rotation")
  let journal=ClaudeAttemptJournal(roomID:UUID(),requestID:UUID().uuidString,identity:ProviderIdentity(id:UUID().uuidString,started:true),folder:folder)
  for _ in 0..<1200 {ClaudeJournalStorage.append(journal.record,folder:folder)}
  await ClaudeJournalStorage.flush()
  let file=folder.appendingPathComponent("attempts.jsonl"),data=try Data(contentsOf:file)
  try check(data.count <= ClaudeJournalStorage.maximumBytes && !data.isEmpty && data.last == 10,"rotation remains bounded with complete JSON lines")
  for line in data.split(separator:10) {_=try JSONDecoder().decode(ClaudeAttemptRecord.self,from:Data(line))}
  let attrs=try FileManager.default.attributesOfItem(atPath:file.path),dirAttrs=try FileManager.default.attributesOfItem(atPath:folder.path)
  try check((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600 && (dirAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o700,"private 0600 file and 0700 journal directory")
  let outside=root.appendingPathComponent("outside");try Data("untouched".utf8).write(to:outside)
  let link=root.appendingPathComponent("linked");try FileManager.default.createSymbolicLink(at:link,withDestinationURL:folder)
  let before=ClaudeJournalStorage.failedWrites
  ClaudeJournalStorage.append(journal.record,folder:link);await ClaudeJournalStorage.flush()
  try check(ClaudeJournalStorage.failedWrites == before+1,"linked journal ancestor refused with observable failure count")
  let bad=root.appendingPathComponent("bad");try FileManager.default.createDirectory(at:bad,withIntermediateDirectories:true)
  try FileManager.default.createSymbolicLink(at:bad.appendingPathComponent("attempts.jsonl"),withDestinationURL:outside)
  ClaudeJournalStorage.append(journal.record,folder:bad);await ClaudeJournalStorage.flush()
  let hard=root.appendingPathComponent("hard-linked");try FileManager.default.createDirectory(at:hard,withIntermediateDirectories:true)
  try FileManager.default.linkItem(at:outside,to:hard.appendingPathComponent("attempts.jsonl"))
  ClaudeJournalStorage.append(journal.record,folder:hard);await ClaudeJournalStorage.flush()
  let lockLink=root.appendingPathComponent("lock-linked");try FileManager.default.createDirectory(at:lockLink,withIntermediateDirectories:true)
  try FileManager.default.createSymbolicLink(at:lockLink.appendingPathComponent(".attempts.lock"),withDestinationURL:outside)
  ClaudeJournalStorage.append(journal.record,folder:lockLink);await ClaudeJournalStorage.flush()
  let outsideText=try String(contentsOf:outside,encoding:.utf8)
  try check(outsideText == "untouched","linked journal file cannot overwrite outside data")
  print("PASS ClaudeAttemptJournalTests: real native subprocesses, privacy, termination, stop, timeout, close, rotation and path boundaries")
 }
}
