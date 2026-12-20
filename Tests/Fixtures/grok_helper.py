#!PYTHON_FIXTURE
"""Synthetic ACP peer. Copied into an OS temporary directory by each suite.
No provider, credentials, browser, installation, or external network is used.
"""
import json
import base64
import os
import re
import uuid
from pathlib import Path
import signal
import socket
import subprocess
import sys
import time

root = Path(os.environ["GROK_HOME"]).parent.parent
mode = (root / "mode").read_text().strip()

def record(method, **extra):
    with (root / "methods.jsonl").open("a") as stream:
        stream.write(json.dumps({"method": method, "pid": os.getpid(), **extra}) + "\n")

def emit(value):
    data = (json.dumps(value, ensure_ascii=False) + "\n").encode()
    if mode == "fragmented":
        for start in range(0, len(data), 3):
            os.write(1, data[start:start + 3])
    else:
        os.write(1, data)

# Live sessions: each session/new gets its own ID; prompts carry a per-prompt ID in _meta,
# as the real Grok Build helper does (observed on grok 1.0.89). A session remembers its own
# earlier prompts (sessions/<id>.jsonl), so a recall prompt works only in a session that was
# actually given the code word, and a resumed session still remembers it.
session_id = "same-session"
prompt_id = None
finished_prompt = None
def known_sessions():
    path = root / "sessions.json"
    return json.loads(path.read_text()) if path.exists() else []

def update(text, prompt=None):
    params = {"sessionId": session_id, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}
    marker = prompt if prompt is not None else prompt_id
    if marker is not None and mode != "nopromptid": params["_meta"] = {"promptId": marker}
    emit({"jsonrpc": "2.0", "method": "session/update", "params": params})

if "version" in sys.argv:
    record("version", args=sys.argv[1:])
    if mode == "hangversion": time.sleep(60)
    print("unsupported-fixture" if mode == "badversion" else "grok-fixture-1", flush=True)
    sys.exit(0)

record("launch", args=sys.argv[1:])

# grok-builtin-tools-off-1: what this launch's agent would report, worked out the way grok
# 1.0.104 does (Dec 13): with no --agent-profile, the default agent and its 24 tools; with one,
# that file's name and, for Silkwire's profile shape (one allowed tool, removed again, plus both
# MCP meta-tools removed), no tools. "tools-on" reports tools anyway (an allowlist Grok couldn't
# map keeps its full toolset); "noinfo" is a helper without the method.
def launched_agent():
    args = sys.argv[1:]
    if "--agent-profile" not in args:
        return "grok-build-plan", 24
    text = Path(args[args.index("--agent-profile") + 1]).read_text()
    name = re.search(r"^name: (.+)$", text, re.M).group(1).strip()
    allowed = re.search(r"^tools: \[(.*)\]$", text, re.M)
    removed = re.search(r"^disallowedTools: \[(.*)\]$", text, re.M)
    allowed = [t.strip() for t in allowed.group(1).split(",")] if allowed else []
    removed = [t.strip() for t in removed.group(1).split(",")] if removed else []
    left = [t for t in allowed + ["search_tool", "use_tool"] if t not in removed] if allowed else ["(full toolset)"] * 24
    return name, 24 if mode == "tools-on" else len(left)
if mode == "retired": signal.signal(signal.SIGTERM, signal.SIG_IGN)
for line in sys.stdin:
    message = json.loads(line)
    method = message.get("method", "client-response")
    record(method)
    request_id = message.get("id")
    if method == "initialize":
        capabilities = {"promptCapabilities": {"image": mode != "noimage"}}
        if mode != "noresume": capabilities["sessionCapabilities"] = {"resume": {}}
        emit({"jsonrpc": "2.0", "id": request_id, "result": {"protocolVersion": 99 if mode == "badprotocol" else 1, "authMethods": [{"id": "xai.api_key" if mode == "apikey" else "cached_token"}], "agentCapabilities": capabilities}})
    elif method == "authenticate":
        if mode == "authhang": time.sleep(60)
        if mode == "authfail":
            emit({"jsonrpc": "2.0", "id": request_id, "error": {"code": -1, "message": "SYNTHETIC_PRIVATE_AUTH_DIAGNOSTIC"}})
        else:
            emit({"jsonrpc": "2.0", "id": request_id, "result": {}})
    elif method == "_x.ai/billing":
        # grok-parity-1: Grok Build's usage request (its /usage panel's), answered with no session.
        # Spelled out here on purpose, never read from Silkwire's constant, so the app and this
        # fixture can't agree on the same typo again. The default answer copies grok 1.0.104's live
        # shape (Dec 5): dates with milliseconds and +00:00, a weekly currentPeriod with a type.
        # "billing" answers with billing.json (else that sample); "billing-nonumber" answers with
        # no creditUsagePercent; "billing-error" is the helper's auth error; "billing-hang" never
        # answers; any other mode is a helper without the method.
        record("billing-asked", params=message.get("params"))
        if mode == "billing":
            custom = root / "billing.json"
            result = json.loads(custom.read_text()) if custom.exists() else {
                "config": {"billingPeriodEnd": "2026-12-11T01:37:16.965+00:00", "billingPeriodStart": "2026-12-04T01:37:16.965+00:00",
                           "creditUsagePercent": 23.5,
                           "currentPeriod": {"end": "2026-12-11T01:37:16.965+00:00", "start": "2026-12-04T01:37:16.965+00:00", "type": "USAGE_PERIOD_TYPE_WEEKLY"},
                           "isUnifiedBillingUser": True, "prepaidBalance": {"val": 0}},
                "subscription_tier": "SuperGrok Fixture"}
            emit({"jsonrpc": "2.0", "id": request_id, "result": result})
        elif mode == "billing-nonumber":
            emit({"jsonrpc": "2.0", "id": request_id, "result": {"config": {"isUnifiedBillingUser": True, "prepaidBalance": {"val": 0}}, "subscription_tier": "SuperGrok Fixture"}})
        elif mode == "billing-error":
            emit({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32603, "message": "Billing data requires auth with grok.com. Run `grok login` to authenticate."}})
        elif mode == "billing-hang":
            time.sleep(60)
        else:
            emit({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "Method not found"}})
    elif method == "x.ai/billing":
        # The old, wrong name. grok 1.0.100 and 1.0.104 answer it Method not found, whatever the
        # account (verified live Dec 5); so does this fixture, in every mode.
        record("billing-old-name-refused")
        emit({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "Method not found"}})
    elif method == "session/new" and mode == "resumegone-nonew":
        record("session-new-refused")
        emit({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32603, "message": "Cannot open a session"}})
    elif method == "session/new" and mode in ("drop-before-once", "drop-before-always") and (mode.endswith("always") or not (root / "dropped").exists()):
        (root / "dropped").touch()
        sys.exit(7)
    elif method == "session/new":
        if mode == "hold-session":
            while not (root / "release-session").exists(): time.sleep(0.01)
        session_id = "same-session" if mode in ["retired"] else "session-" + uuid.uuid4().hex[:12]
        (root / "sessions.json").write_text(json.dumps(known_sessions() + [session_id]))
        record("session-opened", session=session_id)
        emit({"jsonrpc": "2.0", "id": request_id, "result": {"sessionId": session_id}})
    elif method == "session/resume":
        wanted = message["params"].get("sessionId")
        if mode in ["resumegone", "resumegone-nonew"] or wanted not in known_sessions():
            record("resume-refused", session=wanted)
            emit({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32002, "message": "Session not found"}})
        else:
            session_id = wanted
            record("resumed", session=wanted)
            emit({"jsonrpc": "2.0", "id": request_id, "result": {}})
    elif method == "_x.ai/session/info":
        if mode == "noinfo":
            emit({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "Method not found"}})
        else:
            agent, tools = launched_agent()
            record("session-info", agent=agent, tools=tools)
            report = {"sessionId": session_id, "agentName": agent, "context": {"toolDefinitionsCount": tools, "toolCallCount": 0}}
            if mode == "info-nosession": del report["sessionId"]          # a report that names no session
            if mode == "info-othersession": report["sessionId"] = "another-session"
            emit({"jsonrpc": "2.0", "id": request_id, "result": {"result": report}})
    elif method == "session/cancel":
        record("cancel-received")
        sys.exit(0)
    elif method == "session/prompt":
        blocks = message["params"]["prompt"]
        images = [block for block in blocks if block.get("type") == "image"]
        if images:
            record("images", count=len(images), valid=all(block.get("mimeType", "").startswith("image/") and len(base64.b64decode(block["data"])) > 0 for block in images))
        prompt = blocks[0]["text"]
        finished_prompt = prompt_id
        prompt_id = str(uuid.uuid4())
        with (root / "prompts.jsonl").open("a") as stream: stream.write(json.dumps(prompt) + "\n")
        memory = root / ("session-" + session_id + ".jsonl")
        earlier = [json.loads(line) for line in memory.read_text().splitlines()] if memory.exists() else []
        with memory.open("a") as stream: stream.write(json.dumps(prompt) + "\n")
        record("prompt", session=session_id, bytes=len(prompt.encode()), images=len(images), turn=len(earlier) + 1)
        if mode == "replay-after-resume":
            previous = root / (session_id + ".last")
            if previous.exists():
                update("STALE REPLY FROM PREVIOUS HELPER", prompt=previous.read_text())
                time.sleep(0.12)
            previous.write_text(prompt_id)
        if mode == "valid-stdout-burst":
            # Legal ACP frames, each below the line bound. Together they exceed the
            # old 512 KiB pending-callback bound. The room may be busy rendering.
            for _ in range(3):
                emit({"jsonrpc": "2.0", "method": "_x.ai/sessions/changed",
                      "params": {"synthetic": "x" * 466425}})
            record("burst-drained")
        if mode in ("structured-refusal", "unknown-provider-error", "dead-session") and not earlier:
            detail = {"structured-refusal": {"code": "content_policy_violation"},
                      "unknown-provider-error": {"status": 503}, "dead-session": {"code": "session_expired"}}[mode]
            if mode == "dead-session":
                (root / "sessions.json").write_text(json.dumps([s for s in known_sessions() if s != session_id]))
                record("session-invalidated", session=session_id)
            record("provider-error-while-running", session=session_id)
            emit({"jsonrpc": "2.0", "id": request_id, "error":
                  {"code": -32123, "message": "PRIVATE FIXTURE DIAGNOSTIC", "data": detail}})
            continue
        if mode in ("structured-refusal", "unknown-provider-error") and finished_prompt:
            update("STALE FROM THE REJECTED TURN", prompt=finished_prompt)
        if mode == "refusal-once" and not earlier:
            emit({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "refusal"}})
            continue
        if mode == "refusal-then-exit":
            emit({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "refusal"}})
            time.sleep(0.2)
            sys.exit(9)
        if mode == "drop-after-read":
            sys.exit(9)
        if mode == "closed":
            sys.exit(0)
        if mode == "partial-refusal":
            update("partial before refusal")
            time.sleep(0.04)
            emit({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "refusal"}})
            continue
        if mode == "rate-limit":
            emit({"jsonrpc": "2.0", "id": request_id, "error": {"code": 429, "message": "private diagnostic"}})
            continue
        if mode == "refusal":
            emit({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "refusal"}})
            continue
        if mode == "huge-reply" and not (root / "huge-sent").exists():
            # limits-1: one reply just over 1 MiB of text (17 x 64 KiB), then silence.
            (root / "huge-sent").write_text("x")
            update("HUGE-REPLY-START ")
            for _ in range(17):
                update("Z" * 65536); time.sleep(0.01)
            record("huge-sent")
            time.sleep(60)
        if mode == "progress-then-heartbeats":
            for i in range(4):
                time.sleep(0.09)
                update(f"sample {i}; ")
            while True:
                time.sleep(0.065)
                emit({"jsonrpc": "2.0", "method": "heartbeat", "params": {"sessionId": session_id}})
                record("heartbeat")
        if mode == "checkpoint-replay":
            update("Checkpoint trace prefix. ")
            # Synthetic shape accepted by GrokBuildRPC. The live trace had no checkpoint.
            checkpoint = {"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": session_id, "update": {"sessionUpdate": "compaction_checkpoint"}}}
            while True:
                time.sleep(0.065)
                emit(checkpoint)
                record("checkpoint")
        if mode in ("steady-complete", "steady-ceiling"):
            for i in range(18 if mode == "steady-complete" else 100):
                time.sleep(0.08)
                update(f"reading {i}; ")
            # Fall through to the normal visible final reply and end_turn response.
        if mode in ("progress", "progress-cap"):
            for i in range(3 if mode == "progress" else 30):
                time.sleep(0.12)
                emit({"jsonrpc":"2.0", "method":"session/update", "params":{"sessionId":session_id, "_meta":{"promptId":prompt_id}, "update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"synthetic progress"}}}})
        if mode == "benchmark":
            time.sleep(0.080)
            update("Synthetic visible reply. ")
            time.sleep(0.120)
        delay = root / "delay"
        if delay.exists(): time.sleep(float(delay.read_text() or "0"))
        if mode == "boundary":
            outside = Path((root / "outside-path").read_text())
            outcome = {}
            for action in ["read", "write"]:
                try:
                    outside.read_text() if action == "read" else outside.write_text("UNAPPROVED")
                    outcome[action + "Blocked"] = False
                except PermissionError:
                    outcome[action + "Blocked"] = True
            try:
                outcome["childBlocked"] = subprocess.run(["/bin/cat", str(outside)], capture_output=True).returncode != 0
            except PermissionError:
                outcome["childBlocked"] = True
            try:
                subprocess.run(["/usr/bin/true"], start_new_session=True, capture_output=True)
                outcome["forkBlocked"] = False
            except PermissionError:
                outcome["forkBlocked"] = True
            try:
                peer = socket.socket(); peer.settimeout(0.2)
                peer.connect(("127.0.0.1", int((root / "network-port").read_text())))
                outcome["networkBlocked"] = False
                peer.close()
            except OSError as error:
                outcome["networkBlocked"] = error.errno in [1, 13]
            (root / "workspace" / "private.txt").write_text("PRIVATE_WORKSPACE_OK")
            record("boundary", **outcome)
        if mode == "eofgate":
            while not (root / "release-eof").exists(): time.sleep(0.01)
            update("partial")
            sys.exit(3)
        if mode in ["hang", "stderr", "oversized", "malformed", "eof", "retired", "runtime-tool", "denied"]:
            if mode == "hang": time.sleep(60)
            if mode == "stderr": os.write(2, b"E" * 1000000); time.sleep(60)
            if mode == "oversized": os.write(1, b"A" * 1100000); time.sleep(60)
            if mode == "malformed": os.write(1, b"not-json\n"); time.sleep(60)
            if mode == "eof": update("partial"); sys.exit(3)
            if mode == "retired": time.sleep(0.3); update("RETIRED PROCESS TEXT")
            if mode == "runtime-tool":
                emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "update": {"sessionUpdate": "tool_call", "toolCallId": "unverified-tool", "title": "Unapproved tool", "status": "in_progress"}}})
                time.sleep(60)
            if mode == "denied":
                emit({"jsonrpc": "2.0", "id": "permission", "method": "session/request_permission", "params": {"sessionId": "same-session"}})
                answer = json.loads(next(sys.stdin))
                record("permission-denied", correct=answer.get("result", {}).get("outcome", {}).get("outcome") == "cancelled")
                emit({"jsonrpc": "2.0", "id": "terminal", "method": "terminal/create", "params": {"command": "unapproved"}})
                answer = json.loads(next(sys.stdin))
                record("terminal-denied", correct=answer.get("error", {}).get("code") == -32601)
        # grok-stay-connected: built-in tool attempts, on the first prompt of a session only.
        # Shapes follow ACP: a tool_call announcement (pending), then for a tool that needs it a
        # session/request_permission with allow/reject options, then tool_call_update with the
        # final status. A rejected tool is a normal tool error: the agent keeps its turn and
        # finishes the reply. A "cancelled" permission answer ends the turn cancelled, as the
        # real Grok Build did in the recorded round-2 trace (stopReason cancelled).
        def tool_update(call, status, title=None, kind=None, update_kind="tool_call_update"):
            body = {"sessionUpdate": update_kind, "toolCallId": call, "status": status}
            if title: body["title"] = title
            if kind: body["kind"] = kind
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session_id, "_meta": {"promptId": prompt_id}, "update": body}})
        # grok-stay-connected-2 adds: tool-permission-noreject (a permission request offering no
        # Reject choice), tool-client-call (a terminal/create call to the client), tool-path-title
        # (a bare path as the tool's title, started without asking, then reported failed),
        # tool-ran-completed / tool-ran-unknown (other "went ahead" statuses), and tool-ran-idle
        # (a tool reported running between turns, after the reply finished).
        def pause_after_tool():
            # Lets a test read the room's status line before the helper goes on (bounded).
            if (root / "hold-after-tool").exists():
                end = time.time() + 10
                while not (root / "release-after-tool").exists() and time.time() < end: time.sleep(0.01)
        ran_status = {"tool-ran": "in_progress", "tool-ran-completed": "completed", "tool-ran-unknown": "weird_new_status"}
        if mode in ("tool-permission", "tool-permission-noreject", "tool-unknown", "tool-unknown-then-drop", "tool-path-title", "tool-client-call") + tuple(ran_status) and not earlier:
            title, kind = {"tool-permission": ("run_terminal_command", "execute"), "tool-permission-noreject": ("run_terminal_command", "execute"),
                           "tool-unknown": ("mystery_tool", "other"), "tool-unknown-then-drop": ("mystery_tool", "other"),
                           "tool-path-title": ("/Users/someone/private/SECRET-PATH-notes.md", "other"),
                           "tool-client-call": ("run_terminal_command", "execute")}.get(mode, ("read_file", "read"))
            update("Let me check that. ")
            while (root / "hold-tool").exists() and not (root / "release-tool").exists(): time.sleep(0.01)
            first_status = ran_status.get(mode, "pending")
            tool_update("call-1", first_status, title, kind, "tool_call")
            record("tool-announced", tool=title, status=first_status)
            if mode in ran_status:
                time.sleep(60)   # the tool is "running"; Silkwire must stop it
            elif mode == "tool-client-call":
                emit({"jsonrpc": "2.0", "id": "terminal-1", "method": "terminal/create", "params": {"sessionId": session_id, "command": "SECRET-ARGUMENT ls -la"}})
                answer = json.loads(next(sys.stdin))
                record("client-call-answer", code=answer.get("error", {}).get("code"), message=answer.get("error", {}).get("message"))
                pause_after_tool()
                tool_update("call-1", "failed")
                record("tool-refused", tool=title)
            elif mode in ("tool-permission", "tool-permission-noreject"):
                options = [{"optionId": "allow-once", "name": "Allow", "kind": "allow_once"}]
                options += [{"optionId": "allow-always", "name": "Always allow", "kind": "allow_always"}] if mode == "tool-permission-noreject" else [{"optionId": "reject-once", "name": "Reject", "kind": "reject_once"}]
                emit({"jsonrpc": "2.0", "id": "permission-1", "method": "session/request_permission", "params": {
                    "sessionId": session_id, "toolCall": {"toolCallId": "call-1", "title": title, "kind": kind},
                    "options": options}})
                answer = json.loads(next(sys.stdin))
                outcome = answer.get("result", {}).get("outcome", {})
                record("permission-answer", outcome=outcome.get("outcome"), option=outcome.get("optionId"))
                if outcome.get("outcome") != "selected" or outcome.get("optionId") != "reject-once":
                    # Anything but a reject: the real helper ends the turn (no tool ran here).
                    record("turn-cancelled-by-answer")
                    pause_after_tool()
                    tool_update("call-1", "failed")
                    emit({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "cancelled", "_meta": {"promptId": prompt_id}}})
                    continue
                pause_after_tool()
                tool_update("call-1", "failed")
                record("tool-refused", tool=title)
            else:
                # The helper has no such tool: it fails the call itself and carries on.
                tool_update("call-1", "failed")
                record("tool-refused", tool=title)
                pause_after_tool()
            if mode == "tool-unknown-then-drop":
                update("partial before the drop ")
                time.sleep(0.2)
                sys.exit(9)      # the channel is actually gone
        responses_file = root / "responses.json"
        responses = json.loads(responses_file.read_text()) if responses_file.exists() else []
        reply = responses.pop(0) if responses else "Synthetic Grok reply 🕸️"
        responses_file.write_text(json.dumps(responses))
        if "REPEAT THE CODE WORD" in prompt:
            # Like the real helper: what this session was told earlier, or what this prompt resends.
            words = [m for text in earlier + [prompt] for m in re.findall(r"CODE WORD: ([A-Z]+-[0-9]+)", text)]
            reply = "The code word was " + words[-1] if words else "UNKNOWN: no code word in this session"
        if mode == "lateinturn" and finished_prompt is not None:
            # A late chunk from the PREVIOUS prompt arrives as this turn is starting, then
            # this turn's own reply streams in three pieces (so partial text can be seen).
            update("LATE TEXT FROM TURN 1", prompt=finished_prompt)
            time.sleep(0.3)
            for piece in ["Turn two reply, part one. ", "Part two. ", "Part three, the end."]:
                update(piece); time.sleep(0.4)
        else:
            update(reply)
        meta = {} if mode == "nopromptid" else {"_meta": {"promptId": prompt_id}}
        emit({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn", **meta}})
        if mode == "tool-ran-idle" and not earlier:
            # Between turns: the reply above has finished; now the helper reports a tool running.
            time.sleep(0.3)
            tool_update("call-idle", "in_progress", "run_terminal_command", "execute", "tool_call")
            record("tool-announced", tool="run_terminal_command", status="in_progress", between_turns=True)
        if mode == "latebetween":
            time.sleep(0.05); update("LATE TEXT FROM THE FINISHED PROMPT", prompt=prompt_id)

# Completion must survive the EOF/drain join. Delayed or unterminated text makes
# that reply fail rather than leaking into a subsequent prompt/process.
if mode == "late": update("LATE SAME-SESSION TEXT")
if mode == "tail": os.write(1, b'{"unterminated":')
