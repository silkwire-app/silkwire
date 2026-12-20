#!/usr/bin/env python3
"""Drive a launched, committed Staging app through its private offscreen endpoint."""
import argparse, hashlib, importlib.util, json, os, plistlib, shutil, subprocess, time
from pathlib import Path
p=argparse.ArgumentParser();p.add_argument('repo',type=Path);p.add_argument('output',type=Path);args=p.parse_args()
repo=args.repo.resolve();out=args.output.resolve();out.mkdir(parents=True,exist_ok=True)
spec=importlib.util.spec_from_file_location('agent_test',repo/'Scripts/agent-test.py');driver=importlib.util.module_from_spec(spec);spec.loader.exec_module(driver)
checks=[];sequence=0;root=None;process=None;finished=False

def record(name,value):
    (out/(name+'.json')).write_text(json.dumps(value,indent=2,sort_keys=True)+'\n')
def check(ok,label,evidence=None):
    checks.append(dict(check=label,passed=bool(ok),evidence=evidence));record('checks',checks)
    print(('PASS ' if ok else 'FAIL ')+label,flush=True)
    if not ok: raise AssertionError(label)
def cmd(action,allow_error=False,**kw):
    global sequence
    sequence+=1;request=dict(action=action,**kw);response=driver.command(str(root),json.dumps(request))
    record(f'{sequence:03d}-{action}',dict(request=request,response=response))
    if not allow_error and not response.get('ok'):raise RuntimeError(response.get('error'))
    return response

def status(): return cmd('status')['state']
def demo(operation,**kw):return cmd('roomDemo',operation=operation,**kw)
def wait(label,predicate,seconds=25):
    deadline=time.monotonic()+seconds
    while time.monotonic()<deadline:
        s=status()
        if predicate(s):return s
        time.sleep(.15)
    record('timeout-'+label,s);raise TimeoutError(label)
def room(s,r):return next(x for x in s['roomDemo'] if x['id']==r)
def live(s,r):return [x for x in s['transports'] if x['room']==r.lower() and x['live']]
def sends(s,r):return [v for t in s['transports'] if t['room']==r.lower() for v in t['sends']]
def switch(r):
    if status()['activeRoom']!=r:cmd('switchRoom',room=r)
    return wait('switch',lambda s:s['activeRoom']==r and r in s['nativeDrafts'] and s['nativeDraft']==room(s,r)['draft'] and not s['connecting'])
def type_text(text):
    cmd('focus');cmd('typeKeys',text=text)
    return wait('typed',lambda s:s['draft'].endswith(text) and s['nativeDraft'].endswith(text))
def shot(label):
    cmd('screenshot');shutil.copy2(root/'screenshot.png',out/(label+'.png'))
def memory(label,s):
    rss=int(subprocess.check_output(['/bin/ps','-o','rss=','-p',str(s['pid'])],text=True).strip())*1024
    v=dict(pid=s['pid'],processRSSBytes=rss,rooms={r['id']:dict(title=r['title'],serializedBytes=r['serializedBytes'],liveConnections=len(live(s,r['id'])),agents=[t['agent'] for t in live(s,r['id'])]) for r in s['roomDemo']})
    record('memory-'+label,v);return v

def start_reply(r,phrase):
    switch(r);demo('attach',room=r,name=phrase+'-sent.txt',text='sent attachment '+phrase)
    cmd('paste',text='hold this reply '+phrase);cmd('send')
    wait('reply-'+phrase,lambda s:room(s,r)['busy'] and any(x['state']=='streaming' for x in room(s,r)['messages']) and any(t['agent']=='codex' and t['sends'] for t in live(s,r)))
    type_text('Unsent '+phrase)
    demo('attach',room=r,name=phrase+'-draft.txt',text='draft attachment '+phrase)
    demo('submitJob',room=r,title='Synthetic slow job '+phrase)
    return wait('job-'+phrase,lambda s:any(j['phase']=='running' and j['id'] in room(s,r)['executor'].get('active',[]) for j in room(s,r)['jobs']))
try:
    app=repo/'output/staging/Silkwire Staging.app'
    marker=driver.launch(app,offscreen=True);root=Path(marker['root']);marker['purpose']='two-rooms-1';driver.write_json(root/'session.json',marker);record('session',marker)
    s=wait('launch',lambda s:s.get('offscreen') and not s['connecting'] and len(s['nativeDrafts'])>0)
    check(s['simulatedTeammates'] and not s['liveComputerControl'] and s['jobDeskEnabled'],'private offscreen app, fake providers and real durable job desk')
    cmd('resize',width=1800,height=900)
    demo('configure',setupProject=True)
    wait('project-ready',lambda s:not s['connecting'] and len(s['identities'])==2)
    ids={}
    for title,members in [('A own Codex',['codex']),('B shared Codex Claude',['codex','claude']),('C waiting request',['codex'])]:
        r=demo('create',title=title,members=members)['result']['room'];ids[title[0]]=r
        wait('created',lambda s:s['activeRoom']==r and not s['connecting'] and len(live(s,r))==len(members))
    A,B,C=[ids[x] for x in 'ABC'];record('rooms',ids);s=status();memory('before',s)
    switch(A);cmd('paste',text='hold this reply synthetic failure fixture');cmd('send')
    wait('failure-active',lambda s:room(s,A)['busy'] and any(t['sends'] for t in live(s,A)) and any(m['state']=='streaming' for m in room(s,A)['messages']))
    demo('fail',room=A,text=' synthetic failure on demand')
    s=wait('failure-ended',lambda s:not room(s,A)['busy'])
    check(any(m['state']=='failed' for m in room(s,A)['messages']),'slow synthetic provider can explicitly fail on demand')
    switch(B);switch(A)  # A failed provider needs its normal reconnect before another send.
    phraseA='ORCHID-ALPHA-731';phraseB='COBALT-BETA-942'
    start_reply(A,phraseA);s=start_reply(B,phraseB)
    check(all(room(s,r)['busy'] and any(j['phase']=='running' and j['id'] in room(s,r)['executor'].get('active',[]) for j in room(s,r)['jobs']) for r in (A,B)),'two rooms each have active reply and running job with an active executor')
    check(all(room(s,r)['draft']=='Unsent '+ph and [a['name'] for a in room(s,r)['attachments']]==[ph+'-draft.txt'] for r,ph in [(A,phraseA),(B,phraseB)]),'typed unsent drafts and attachments belong to their rooms')
    check(all(len([t for t in live(s,r) if t['agent']=='codex'])==1 for r in (A,B)) and len(live(s,B))==2 and next(t['identity'] for t in live(s,A) if t['agent']=='codex')!=next(t['identity'] for t in live(s,B) if t['agent']=='codex'),'same Codex provider in own and shared rooms, one connection per membership')
    check(all(phraseA in v['prompt'] and phraseB not in v['prompt'] for v in sends(s,A) if 'synthetic failure fixture' not in v['prompt'].split('CURRENT REQUEST FROM JASON:')[-1]) and all(phraseB in v['prompt'] and phraseA not in v['prompt'] for v in sends(s,B)),'distinct test phrases reach only their own provider context')
    demo('stream',room=A,text=' A controlled stream chunk');demo('stream',room=B,text=' B controlled stream chunk')
    s=wait('phrased-replies',lambda s:all(any(m['author']!='Jason' and ph in m['text'] for m in room(s,r)['messages']) for r,ph in [(A,phraseA),(B,phraseB)]))
    check(all(other not in json.dumps(room(s,r)) for r,other in [(A,phraseB),(B,phraseA)]),'interleaved replies and attachments show no cross-room phrase leakage')
    # Mount both real app columns and capture their live controls.
    demo('panes',rooms=[A]);time.sleep(.4);shot('two-active-room-columns');memory('both-busy',status())
    original={r:room(s,r) for r in (A,B)}
    for index in range(20):
        r=A if index%2==0 else B;s=switch(r)
        # Pane controls refresh on the next UI turn; a cached resting state is not a stopped provider.
        s=wait('pane-state-settled',lambda s:all(room(s,q)['busy'] for q in (A,B)))
        check(room(s,r)['draft']==original[r]['draft'] and s['nativeDraft']==original[r]['draft'] and room(s,r)['attachments']==original[r]['attachments'] and all(room(s,q)['busy'] for q in (A,B)),f'mid-reply switch {index+1:02d} preserves native draft, attachment and both replies')
    allDispatches=[(t['room'],t['agent'],v['requestID']) for t in s['transports'] for v in t['sends']]
    check(len(allDispatches)==len(set(allDispatches)),'20 switches dispatch no provider action twice')
    # A third work request exercises the real durable host queue with two rooms busy.
    demo('submitJob',room=A,title='Third synthetic work request')
    s=wait('third-job',lambda s:len(room(s,A)['jobs'])==2 and room(s,A)['jobs'][1]['phase']=='queued')
    check(room(s,A)['jobs'][0]['phase']=='running' and room(s,B)['jobs'][0]['phase']=='running','third work request queued without stopping either room job')
    # Default capacity is five. Lower only the existing test seam to demonstrate its two-room notice.
    demo('configure',workingRoomLimit=2);switch(C);type_text('Third request draft stays');demo('attach',room=C,name='third-draft.txt',text='third attachment')
    s=status();blocked=cmd('send',allow_error=True)
    check(not blocked['ok'] and 'two rooms' in s['capacityNotice'].lower() and 'draft' in s['capacityNotice'].lower() and room(s,C)['draft']=='Third request draft stays' and len(room(s,C)['attachments'])==1 and not sends(s,C) and all(room(s,r)['busy'] for r in (A,B)),'third room gets explicit two-room capacity notice; draft retained; other replies continue')
    shot('third-request-capacity')
    switch(A);jobA=room(s,A)['jobs'][0]['id'];jobB=room(s,B)['jobs'][0]['id']
    beforeB=sends(s,B);beforeStopsB=sum(t['stops'] for t in live(s,B))
    demo('stopReply',room=A)
    s=wait('stop-A',lambda s:not room(s,A)['busy'])
    check(room(s,B)['busy'] and sends(s,B)==beforeB and sum(t['stops'] for t in live(s,B))==beforeStopsB and all(j['phase']=='running' for j in room(s,B)['jobs']),'room A reply Stop leaves room B reply, connection and job untouched')
    demo('stopJob',room=A,job=jobA)
    s=wait('stop-job-A',lambda s:room(s,A)['jobs'][0]['stopRequested'] and room(s,A)['jobs'][0]['phase']=='stopping' and jobA in room(s,A)['executor'].get('joining',[]))
    check(room(s,A)['jobs'][0]['phase']=='stopping' and room(s,B)['jobs'][0]['phase']=='running' and room(s,B)['busy'],'room A job Stop fences only its own job')
    demo('endJob',room=A,job=jobA)
    s=wait('queue-start',lambda s:room(s,A)['jobs'][1]['phase']=='running' and room(s,A)['jobs'][1]['id'] in room(s,A)['executor'].get('active',[]) and not room(s,A)['busy'])
    demo('disconnect',room=A,agent='codex')
    s=wait('disconnect-A',lambda s:len(live(s,A))==0)
    check(any(t['agent']=='codex' and t['live'] for t in live(s,B)) and room(s,B)['busy'] and room(s,B)['jobs'][0]['phase']=='running','disconnect Codex in A only; shared-room Codex reply and job continue')
    # Restart while jobs are unfinished: the real host recovers needsReview without executing them.
    switch(B);s=status();beforeRestart={r:room(s,r) for r in (A,B,C)};record('before-restart',s);memory('before-restart',s);shot('before-restart')
    cmd('quit')
    deadline=time.monotonic()+12
    while time.monotonic()<deadline:
        result=subprocess.run(['/bin/kill','-0',str(marker['pid'])],capture_output=True)
        if result.returncode:break
        time.sleep(.1)
    check(result.returncode!=0,'private app quits before reopening')
    previousInstance=json.loads((root/'controller.json').read_text())['instance']
    with (out/'reopen-app.log').open('wb') as log:
        process=subprocess.Popen([str(root/'Silkwire Agent Test.app/Contents/MacOS/Silkwire')],env={'PATH':'/usr/bin:/bin','HOME':str(root),'TMPDIR':str(root/'tmp')+'/'},stdout=log,stderr=log)
    oldInstance=previousInstance
    deadline=time.monotonic()+20
    while time.monotonic()<deadline:
        if json.loads((root/'controller.json').read_text())['instance']!=oldInstance:break
        time.sleep(.1)
    s=wait('reopen',lambda s:s['pid']==process.pid and not s['connecting'] and all(all(j['phase'] not in ['running','queued','stopping'] for j in room(s,r)['jobs']) for r in (A,B)));record('after-restart',s)
    for r in (A,B,C):
        after=room(s,r);before=beforeRestart[r]
        check(after['draft']==before['draft'] and after['attachments']==before['attachments'],f'{before["title"]}: draft and attachment identities/hashes survive process restart')
        beforeMessages={m['id']:m for m in before['messages']};afterMessages={m['id']:m for m in after['messages']}
        check(all(k in afterMessages and afterMessages[k]['text'].startswith(m['text']) and all(afterMessages[k][field]==m[field] for field in ['author','requestID','attachments']) for k,m in beforeMessages.items()),f'{before["title"]}: every message ID, text and attachment survives process restart')
    check(all(not t['sends'] for t in s['transports']) and all(not room(s,r)['executor'].get('starts',[]) and not room(s,r)['executor'].get('active',[]) for r in (A,B)),'reopen dispatches no provider or executor action twice')
    check(all(j['phase']=='needsReview' for r in (A,B) for j in room(s,r)['jobs'] if j['id']!=jobA),'unfinished jobs reopen as Needs review without replay')
    check(all([j['id'] for j in room(s,r)['jobs']]==[j['id'] for j in beforeRestart[r]['jobs']] for r in (A,B)),'job identities/counts survive restart; no duplicate submissions')
    for r in (A,B,C):switch(r)
    s=status();memory('after-reopen',s);shot('after-reopen')
    cmd('quit');process.wait(timeout=12);process=None;finished=True
    shutil.copy2(root/'app.log',out/'launch-app.log')
    record('result',dict(passed=True,checks=len(checks),session=str(root),roomIDs=ids,defaultRoomLimit=5,capacityExerciseLimit=2,method='Real launched SwiftUI app; private local event queue for native typing; app action methods for room, Stop, attachment and job controls; real host/runner with synthetic in-process executors. No global input, provider or network.'))
except BaseException as error:
    record('result',dict(passed=False,error=repr(error),session=str(root),checks=len(checks)))
    raise
finally:
    if root and not finished:
        try:cmd('quit')
        except Exception:pass
    if process and process.poll() is None:process.terminate();process.wait(timeout=10)
