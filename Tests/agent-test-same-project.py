#!/usr/bin/env python3
"""Private offscreen ONE-Project verification. Exit 1 means observed acceptance failure."""
import argparse,importlib.util,json,shutil,time,subprocess
from pathlib import Path
p=argparse.ArgumentParser();p.add_argument('repo',type=Path);p.add_argument('evidence',type=Path);a=p.parse_args();repo=a.repo.resolve();out=a.evidence.resolve();out.mkdir(parents=True,exist_ok=True)
spec=importlib.util.spec_from_file_location('driver',repo/'Scripts/agent-test.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
root=None;exit_code=2
try:
 m=d.launch(repo/'output/staging/Silkwire Staging.app',True,'same-project');root=Path(m['root']);(out/'session.json').write_text(json.dumps(m,indent=2)+'\n')
 v=d.command(str(root),json.dumps({'action':'sameProjectRun'}));(out/'start-response.json').write_text(json.dumps(v,indent=2)+'\n');assert v['ok'],v
 evidence=Path(v['result']['evidence']);deadline=time.monotonic()+480
 while not (evidence/'result.json').exists():
  if time.monotonic()>deadline:raise TimeoutError('Verification did not finish')
  time.sleep(.25)
 result=json.loads((evidence/'result.json').read_text());shutil.copytree(evidence,out/'verification',dirs_exist_ok=True)
 shutil.copytree(Path(m['scenarioWorkspace']),out/'synthetic-workspaces',dirs_exist_ok=True)
 shutil.copy2(root/'app.log',out/'app.log')
 exit_code=0 if result.get('allChecksPassed') else 1 if result.get('verificationComplete') else 2
 (out/'result.json').write_text(json.dumps(dict(result,exitCode=exit_code,method='Launched offscreen SwiftUI app; scripted providers, real WORK_PROJECT brokers, Git workspaces, sandboxed commands, job host and cleanup'),indent=2)+'\n')
 print(json.dumps(result,indent=2),flush=True)
except Exception as e:
 (out/'driver-error.json').write_text(json.dumps({'error':repr(e),'exitCode':2},indent=2));raise
finally:
 if root:
  try:d.command(str(root),'{"action":"quit"}')
  except Exception:pass
raise SystemExit(exit_code)
