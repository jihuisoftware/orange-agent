#!/usr/bin/env python3
"""Real pinned model -> explicit isolated-owner approval -> real file -> durable recovery.

No synthetic model replies and no auto-approval in product code. This acceptance
driver only approves bounded reads of the fixture it creates itself.
"""
from contextlib import ExitStack
from local_test_model_memory import check_budget, weight_slot
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import selectors
import shutil
import sqlite3
import subprocess
import tempfile
import time
import uuid

ROOT=Path(__file__).resolve().parents[1]
PRIVATE=ROOT/'.local/model-runtime'
REPORT=ROOT/'.local/real-agent'
parser=argparse.ArgumentParser()
parser.add_argument('--required-tool',choices=['read_file','search_files','search_text','ask_user'],default='read_file')
parser.add_argument('--model-protocol',choices=['chat_completions','responses'],default='chat_completions')
parser.add_argument('--model-runtime-root',type=Path,default=PRIVATE)
parser.add_argument('--verify-skills',action='store_true',help='Also run a digest-pinned, tool-free text summary and pin the read-only question template')
parser.add_argument('--verify-local-package',action='store_true',help='Install a reviewed local template and execute it using the real CPU model')
parser.add_argument('--verify-code-review',action='store_true',help='Review a selected local repository with a pinned model and require a sourced finding')
parser.add_argument('--review-model-7b',type=Path,help='Explicit separately supplied SHA-pinned 7B code-review qualification weight')
parser.add_argument('--verify-patch-skill',type=Path,help='Verify the explicit official edit template with the supplied SHA-pinned 7B model')
parser.add_argument('--verify-weight-admission',action='store_true',help='Run a real small model using a 7B alias and reject the persisted qualified template before inference')
parser.add_argument('--host-protocol',action='store_true',help='Use versioned thread creation, scoped approval, event replay and cancellation')
parser.add_argument('--scheduled-summary',action='store_true',help='Run one actually due zero-credit local schedule through the foreground watcher')
parser.add_argument('--checkpoint-fork',action='store_true',help='Fork a retained checkpoint and verify a separate approved 0.5B file read')
parser.add_argument('--checkpoint-lineage',action='store_true',help='Perform the bounded read through versioned original-checkpoint CLI resumes')
parser.add_argument('--checkpoint-archive',type=Path,help='Build the checkpoint CLI and model supervisor from the selected immutable shared-runtime source archive')
parser.add_argument('--checkpoint-sha256')
parser.add_argument('--reference-rig-binary',type=Path,help='Explicit isolated test-only Rig projection binary')
parser.add_argument('--reference-rig-sha256')
parser.add_argument('--reference-codex-volume')
parser.add_argument('--reference-docker-context',default='colima-orange-agent')
parser.add_argument('--host-queued-input',action='store_true',help='Queue an actual user update after model proposal and before approval')
parser.add_argument('--host-tool-view',action='store_true',help='Change the next-step model catalogue after a real tool proposal')
parser.add_argument('--host-pause',action='store_true')
parser.add_argument('--loop-matrix',action='store_true',help='Run additional local tasks against the same 0.5B model')
parser.add_argument('--loop-corpus',type=Path)
parser.add_argument('--invocation-attribution',action='store_true',help='Exercise three local auxiliary purposes charged to the original invocation budget')
parser.add_argument('--provider-route',action='store_true',help='Test a pinned LocalOnly 0.5B provider with an actual egress witness')
parser.add_argument('--ordered-quote-corpus',type=Path,help='Test a distinct explicit quotation contract using the fixed two-file comparison corpus')
parser.add_argument('--desktop-quote-instruction',action='store_true',help='Repeat the exact native desktop two-file request')
parser.add_argument('--keep-pair-tool-view',action='store_true',help='A/B control retaining the original two-file model tool schema')
parser.add_argument('--verify-personal-edit',action='store_true',help='Exercise the generic editing path with the actual pinned small model and an owned file')
parser.add_argument('--verify-personal-create',action='store_true',help='Create one approved file and verify its actual bytes and durable operation count')
args=parser.parse_args()
if args.verify_personal_create:
    if any(key not in ('verify_personal_create','model_runtime_root') and val!=parser.get_default(key) for key,val in vars(args).items()):
        parser.error('Run file creation as an independent small-model case')
    REPORT=ROOT/'.local'/'real-agent-personal-create'
if args.verify_personal_edit:
    if any(key not in ('verify_personal_edit','model_runtime_root') and val!=parser.get_default(key) for key,val in vars(args).items()):
        parser.error('Run personal editing as an independent small-model case')
    REPORT=ROOT/'.local'/'real-agent-personal-edit'

if args.desktop_quote_instruction and not args.ordered_quote_corpus:parser.error('Desktop quotation requires the pinned corpus')
if (args.ordered_quote_corpus or args.provider_route or args.invocation_attribution) and any(vars(args)[name] for name in ('loop_matrix','review_model_7b','verify_patch_skill','verify_code_review','verify_weight_admission','verify_skills','verify_local_package','checkpoint_lineage','host_protocol','scheduled_summary')):
    parser.error("Explicit ordered quotations use the independent 0.5B fixture")
if args.keep_pair_tool_view and not args.loop_matrix:parser.error('The pair profile belongs to the loop matrix')
if args.loop_corpus and not args.loop_matrix:parser.error('The comparison corpus belongs to the loop task suite')
loop_corpus=None
if args.loop_corpus:
    from loop_test_corpus import load
    loop_corpus=load(args.loop_corpus)
if args.loop_matrix and not (args.host_protocol and args.host_pause and args.host_tool_view and args.host_queued_input):
    parser.error('The repeated loop suite includes all scoped Host controls')
if args.host_pause and (not args.host_protocol or args.reference_rig_binary or args.reference_codex_volume):
    parser.error('Pause acceptance requires an independent Host scenario')
if args.host_tool_view and (not args.host_protocol or args.reference_rig_binary or args.reference_codex_volume):
    parser.error('The tool view case requires an independent Host protocol scenario')
if args.host_queued_input and (not args.host_protocol or args.reference_rig_binary or args.reference_codex_volume):parser.error('The queue case requires the independent typed Host protocol scenario')
if args.reference_codex_volume and (not args.host_protocol or args.reference_rig_binary):
    parser.error('Choose an independent local Host sidecar comparison')
if bool(args.reference_rig_binary)!=bool(args.reference_rig_sha256) or (args.reference_rig_binary and not args.host_protocol):
    parser.error('A fixed Rig binary requires its digest and the Host protocol scenario')
if args.host_protocol and (not args.checkpoint_lineage or args.scheduled_summary or args.checkpoint_fork):parser.error("Choose the typed Host checkpoint scenario independently")
if args.scheduled_summary and not args.checkpoint_lineage:parser.error("Scheduled verification requires the fixed checkpoint read profile")
if args.checkpoint_fork and not args.checkpoint_lineage:parser.error("Fork qualification requires checkpoint lineage")
if bool(args.checkpoint_archive)!=bool(args.checkpoint_sha256) or (args.checkpoint_archive and not args.checkpoint_lineage):
    parser.error('The source archive and digest must be used together for the checkpoint qualification')
if args.checkpoint_lineage and (args.required_tool!='read_file' or args.verify_skills or args.verify_local_package or args.verify_code_review or args.review_model_7b or args.verify_patch_skill or args.verify_weight_admission):
    parser.error('The checkpoint qualification uses the fixed 0.5B read-file test')
if args.verify_weight_admission and (args.verify_patch_skill or args.verify_code_review or args.verify_skills or args.verify_local_package or args.required_tool!='read_file'):
    parser.error('Weight admission uses an independent small-model fixture')
if args.verify_patch_skill and (args.verify_code_review or args.review_model_7b or args.verify_skills or args.verify_local_package or args.required_tool!='read_file'):
    parser.error('The patch qualification requires its own edit fixture')
if args.review_model_7b and not args.verify_code_review:parser.error('The optional 7B profile applies only to code-review qualification')
if args.verify_code_review and (args.required_tool != 'read_file' or args.verify_skills or args.verify_local_package):
    parser.error('The source-review fixture has its own repository and read-only scope')
if args.verify_local_package: args.verify_skills=True
PRIVATE=args.model_runtime_root.resolve()
if args.model_protocol!='chat_completions':
    REPORT=ROOT/'.local'/('real-agent-'+args.model_protocol)
if args.verify_code_review:REPORT=ROOT/'.local'/('real-agent-code-review-7b' if args.review_model_7b else 'real-agent-code-review')
if args.verify_patch_skill:REPORT=ROOT/'.local'/'real-agent-patch-skill'
if args.verify_skills:REPORT=ROOT/'.local'/('real-agent-local-package' if args.verify_local_package else 'real-agent-skills')
if args.verify_weight_admission:REPORT=ROOT/'.local'/'real-agent-mismatched-weight'
if sum(bool(x) for x in (args.provider_route,args.ordered_quote_corpus,args.invocation_attribution))>1:parser.error('Select a single model fixture')
if args.invocation_attribution:REPORT=ROOT/'.local'/('real-agent-invocation-attribution-'+args.model_protocol)
if args.provider_route:REPORT=ROOT/'.local'/('real-agent-provider-route-'+args.model_protocol)
if args.ordered_quote_corpus:REPORT=ROOT/'.local'/("real-agent-ordered-quote-"+args.model_protocol)
default_target=Path(os.environ.get('CARGO_TARGET_DIR',ROOT/'target')).resolve()

def digest(path):
    value=hashlib.sha256()
    with path.open('rb') as stream:
        for data in iter(lambda:stream.read(1024*1024),b''):value.update(data)
    return value.hexdigest()

def write(path,value):
    descriptor=os.open(path,os.O_CREAT|os.O_WRONLY|os.O_NOFOLLOW,0o600)
    with os.fdopen(descriptor,'w') as stream:
        stream.truncate();json.dump(value,stream);stream.flush();os.fsync(stream.fileno())

def main(stack):
    os.umask(0o077)
    test_run_id=uuid.uuid4().hex
    write(REPORT/'last-report.json',{'passed':False,'phase':'preparing','test_run_id':test_run_id})
    source=ROOT;target=default_target
    if args.checkpoint_archive:
        from checkpoint_runtime_source import unpack_runtime
        temp=Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='oa-checkpoint-release-')))
        source=unpack_runtime(args.checkpoint_archive,args.checkpoint_sha256,temp/'source',ROOT)
        target=temp/'build'
        assert (source/'config/local-model.lock.json').read_bytes()==(ROOT/'config/local-model.lock.json').read_bytes()
    lock=json.loads((ROOT/'config/local-model.lock.json').read_text())
    build=json.loads((PRIVATE/'build.json').read_text())
    backend=PRIVATE/'build/bin/llama-server';model=PRIVATE/(lock['model']['sha256']+'.gguf')
    model_version='qwen7b-reviewed-cpu-v1' if args.verify_weight_admission else 'qwen-agent-test-v1'
    if args.provider_route or args.invocation_attribution:model_version='qwen-local-test-v1'
    context_tokens=8192 if args.verify_weight_admission else 4096
    if args.review_model_7b or args.verify_patch_skill:
        lock['model']=json.loads((ROOT/'config/local-code-review-model.lock.json').read_text())
        model=(args.review_model_7b or args.verify_patch_skill).resolve(strict=True)
        model_version='qwen7b-edit-candidate-v1' if args.verify_patch_skill else lock['model']['model_version'];context_tokens=lock['model']['context_tokens']
    if not model.is_file() or model.stat().st_size!=lock['model']['bytes'] or digest(model)!=lock['model']['sha256']:raise RuntimeError('Pinned actual model required')
    if build['backend_commit']!=lock['backend']['commit'] or build['gpu_enabled'] or digest(backend)!=build['executable_sha256']:raise RuntimeError('Verified fixed CPU backend required')
    check_budget(lock['model'])
    rustup=shutil.which('rustup') or '/opt/homebrew/opt/rustup/bin/rustup'
    cargo=Path(subprocess.check_output([rustup,'which','--toolchain','stable','cargo'],text=True).strip())
    env=os.environ.copy();env['PATH']=str(cargo.parent)+os.pathsep+env.get('PATH','');env['CARGO_TARGET_DIR']=str(target)
    subprocess.run([str(cargo),'build','-p','orange-agent-runtime','--example','local-agent','--locked'],cwd=source,env=env,check=True)
    subprocess.run([str(cargo),'build','-p','orange-model-runtime','--bin','orange-model-host','--locked'],cwd=source,env=env,check=True)
    REPORT.mkdir(parents=True,exist_ok=True,mode=0o700)
    result={'scope':'actual pinned CPU model, isolated local file, explicit test-owner approvals and SQLite recovery; not hosted Agent, public identity, charges or GPU',
            'model_sha256':lock['model']['sha256'],'backend_commit':lock['backend']['commit'],'phases':[],'approved_operations':0,'passed':False,'test_run_id':test_run_id,'model_protocol':args.model_protocol,'required_tool':args.required_tool,'observed_tools':[]}
    # Short private root avoids Unix socket path limits. Never use user-selected directories.
    with tempfile.TemporaryDirectory(prefix='oa-real-',dir='/private/tmp' if os.uname().sysname=='Darwin' else None) as temporary:
        base=Path(temporary).resolve();runtime=base/('durable-model-state-'*6);ipc=base/'m';state=base/'j';workspace=base/'w'
        for folder in [runtime,ipc,state,workspace]:folder.mkdir(mode=0o700)
        result['separate_private_ipc']=True
        result['durable_socket_path_bytes']=len(os.fsencode(runtime/'engine.sock'))
        result['actual_socket_path_bytes']=len(os.fsencode(ipc/'engine.sock'))
        if result['durable_socket_path_bytes']<=100 or result['actual_socket_path_bytes']>100:raise RuntimeError('Long-state/short-IPC regression not exercised')
        sentinel='ORANGE_EVIDENCE_'+(loop_corpus['proof_nonce'] if loop_corpus else uuid.uuid4().hex)
        (workspace/'proof.txt').write_text(sentinel+'\n')
        nonce=uuid.uuid4().hex+uuid.uuid4().hex;instance=uuid.uuid4().hex
        host_profile={'protocol':1,'runtime_directory':str(runtime),'socket_directory':str(ipc),'executable':str(backend),'executable_sha256':build['executable_sha256'],
            'model':str(model),'model_sha256':lock['model']['sha256'],'model_bytes':lock['model']['bytes'],'model_version':model_version,'context_tokens':context_tokens,
            'startup_timeout_seconds':120,'control_nonce':nonce,'instance_id':instance}
        if args.verify_patch_skill:host_profile['inference_threads']=4
        write(runtime/'profile.json',host_profile)
        stack.enter_context(weight_slot(model,lock['model']))
        with (runtime/'host.log').open('w') as log:
            host=subprocess.Popen([str(target/'debug/orange-model-host'),str(runtime/'profile.json')],cwd=ROOT,env={'PATH':'/usr/bin:/bin'},stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log,text=True)
            try:
                host.stdin.write('auth '+nonce+'\n');host.stdin.flush()
                selector=selectors.DefaultSelector();selector.register(host.stdout,selectors.EVENT_READ)
                for _ in range(30):
                    if host.poll() is not None:raise RuntimeError('Actual model host exited before ready')
                    host.stdin.write('ping\n');host.stdin.flush()
                    if selector.select(5):break
                else:raise RuntimeError('Actual model readiness deadline')
                ready=json.loads(host.stdout.readline());selector.close()
                if ready['record']['phase']!='ready' or ready['record']['instance_id']!=instance:raise RuntimeError('Wrong model instance')
                if args.verify_patch_skill:
                    if ready.get('inference_threads')!=4 or len(ready.get('execution_profile_digest',''))!=64:
                        raise RuntimeError('Unexpected local CPU allocation')
                    result['inference_threads']=ready['inference_threads']
                    result['execution_profile_digest']=ready['execution_profile_digest']
                config={'run':{'owner':'real-agent-fixture-owner','run_id':uuid.uuid4().hex,'policy':'read-only-fixture-v1','environment':'pending-grant-info','model_version':model_version,
                    'max_steps':12,'max_invocations':6,'max_output_tokens':256,'deadline_unix':int(time.time())+(600 if args.review_model_7b or args.verify_patch_skill else 180)},'grant_id':'real-agent-fixture-grant','workspace':str(workspace),
                    'journal':str(state/'journal.sqlite'),'private_roots':list(dict.fromkeys(map(str,[runtime,ipc,state,PRIVATE,model.parent]))),'model_socket':str(ipc/'engine.sock'),'model_protocol':args.model_protocol,
                    'model_key_file':str(runtime/'api.key'),'context_tokens':context_tokens,
                    'prompt':'Use read_file to read the existing workspace file proof.txt with the relative path proof.txt. Do not guess its content. After the tool result is returned, answer with the exact file text.'}
                if args.required_tool=='search_files':
                    config['prompt']='Perform these steps in order. First call search_files with exactly these arguments: {"path":".","glob":"proof.txt"}. Use the literal filename proof.txt as the glob, not a wildcard. Wait for its result. Then call read_file with exactly {"path":"proof.txt"}. Finally answer with the exact file text. Do not invent content or call read_file before receiving the search result.'
                elif args.required_tool=='search_text':
                    config['prompt']='Call search_text with exactly these arguments: {"path":".","query":"ORANGE_EVIDENCE_"}. Do not add optional fields. Do not call read_file. Wait for the search result. Then answer with the exact complete matching line text from its excerpt. Do not invent or shorten the content.'
                if args.required_tool=='ask_user':
                    config['user_questions']=True
                    config['prompt']='First call ask_user with exactly these arguments: {"questions":[{"prompt":"Which file should I read?"}]}. Wait for the user answer. Do not call any filesystem tool before that answer. After receiving the answers array, your next response must call read_file with path equal to the answered filename. Do not produce prose or merely repeat the filename. Only after receiving the read_file result may you return the exact file content. The task is not complete until the file content is returned.'
                path=state/'agent.json';write(path,config)
                def invoke(operation,*arguments,expect_error=False,input_json=None,expected_denial=None,expected_host_code=None):
                    started=time.monotonic()
                    child=subprocess.Popen([str(target/'debug/examples/local-agent'),str(path),operation,*arguments],cwd=ROOT,env={'PATH':'/usr/bin:/bin'},stdin=subprocess.PIPE if input_json is not None else subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
                    try:
                        for _ in range(25):
                            try:out,error=child.communicate(input=json.dumps(input_json) if input_json is not None and _==0 else None,timeout=5);break
                            except subprocess.TimeoutExpired:host.stdin.write('ping\n');host.stdin.flush()
                        else:raise RuntimeError('Bounded CLI transition deadline')
                        if args.verify_code_review or args.verify_patch_skill:
                            variants=[line.split('=',1)[1] for line in error.splitlines()
                                      if line.startswith('model_gateway_rejected kind=') and line.split('=',1)[1] in
                                      ('Unavailable','Limit','Protocol','Incomplete','Invalid','Cancelled')]
                            result.setdefault('cli_transitions',[]).append({'command':operation,'seconds':round(time.monotonic()-started,2),'gateway_errors':variants})
                        if expected_host_code is not None:
                            expected={"schema_version":1,"result":{"type":"error","code":expected_host_code}}
                            if child.returncode==0 or json.loads(out)!=expected:raise RuntimeError("Incorrect typed denial: "+out[:180])
                            return None
                        if expected_denial:
                            if child.returncode==0 or expected_denial not in error:raise RuntimeError('Expected '+operation+' refusal: '+error[:500])
                            return None
                        if expect_error:
                            if child.returncode==0 or 'ApprovalRequired' not in error:raise RuntimeError('Unapproved tool was not explicitly rejected')
                            return None
                        if child.returncode:raise RuntimeError('Local Agent transition failed: '+error[:1000])
                        return json.loads(out)
                    finally:
                        if child.poll() is None:child.kill();child.wait()
                config['run']['environment']=invoke('grant-info')['environment'];write(path,config)
                if args.verify_personal_create:
                    from personal_create_acceptance import exercise
                    result['required_tool']='write_file'
                    result['creation']=exercise(config,workspace,lambda:write(path,config),invoke)
                    result.update(observed_tools=['write_file'],approved_operations=1,passed=True)
                    return result
                if args.verify_personal_edit:
                    from personal_edit_acceptance import exercise
                    result['required_tool']='apply_patch'
                    result['edit']=exercise(config,workspace,lambda:write(path,config),invoke)
                    result.update(observed_tools=['apply_patch','read_file'],approved_operations=2,passed=True)
                    return result
                if args.invocation_attribution:
                    from local_invocation_acceptance import exercise
                    config['run']['deadline_unix']=int(time.time())+900
                    write(path,config)
                    result['attribution']=exercise(config,lambda cfg:write(path,cfg),invoke,workspace)
                    result.update(passed=True,model_invocations=5,approved_operations=1)
                    return result
                if args.provider_route:
                    from local_route_acceptance import exercise
                    result['local_route']=exercise(config,lambda cfg:write(path,cfg),invoke)
                    result.update(passed=True,model_invocations=1)
                    return result
                if args.ordered_quote_corpus:
                    from loop_test_corpus import load
                    from ordered_quote_acceptance import verify
                    config['run'].update(max_steps=12,max_invocations=4,deadline_unix=int(time.time())+900)
                    write(path,config)
                    result['corpus_sha256']=digest(args.ordered_quote_corpus)
                    result['ordered_quotes']=verify(config,workspace,load(args.ordered_quote_corpus),invoke,desktop=args.desktop_quote_instruction)
                    case=result['ordered_quotes']
                    result.update(approved_operations=case['approved_reads'],model_invocations=case['committed_model_calls'],observed_tools=['read_file'],passed=True)
                    return result
                if args.verify_weight_admission:
                    original=json.loads(json.dumps(config))
                    pin=next(s['pin'] for s in invoke('skills') if s['pin']['id']=='orange.code-review')
                    config['run']['run_id']=uuid.uuid4().hex
                    config['skill']=pin;write(path,config)
                    invoke('enable-skill','0')
                    if invoke('start')['phase']!='ready':raise RuntimeError('Expected a durable queued Run')
                    del config['skill'];write(path,config)
                    invoke('step',expected_denial='qualified model process mismatch')
                    with sqlite3.connect(config['journal']) as db:
                        count=db.execute('SELECT count(*) FROM runtime_invocations WHERE run_id=?',(config['run']['run_id'],)).fetchone()[0]
                    if count!=0 or invoke('skill-binding')!=pin:raise RuntimeError('Wrong weights obtained model access or removed the binding')
                    if ready['record']['model_sha256']!=lock['model']['sha256'] or ready['record']['model_version']!=model_version:
                        raise RuntimeError('The fixture did not actually run the small weights under the qualified alias')
                    result['wrong_weight_denied']={'actual_sha256':ready['record']['model_sha256'],'claimed_alias':model_version,'model_dispatches':count,'configuration_pin_removed':True}
                    config=original;write(path,config)
                if args.verify_patch_skill:
                    import patch_skill_fixture
                    original=json.loads(json.dumps(config))
                    result['patch_skill']=patch_skill_fixture.verify(config,workspace,lambda:write(path,config),invoke)
                    config=original;write(path,config)
                if args.verify_code_review:
                    original=json.loads(json.dumps(config))
                    subprocess.run(['git','init','--quiet',workspace],check=True)
                    source=workspace/'invoice.py'
                    source.write_text('def invoice_total(unit_price, quantity):\n    """Return the total price for all units."""\n    return unit_price + quantity\n')
                    def status():
                        return subprocess.check_output(['git','-C',workspace,'status','--porcelain=v1','-z'])
                    before_status=status();before_digest=digest(source)
                    choice=next(row for row in invoke('skills') if row['pin']['id']=='orange.code-review')
                    if choice['enabled'] or choice['tools']!=['read_file','search_text']:raise RuntimeError('Unexpected review permissions')
                    config['skill']=choice['pin'];config['run']['run_id']=uuid.uuid4().hex
                    config['prompt']='Read invoice.py with read_file. Review invoice_total for correctness against its docstring and explain your finding and recommended fix.'
                    write(path,config);config['skill_activation_revision']=invoke('enable-skill','0')['revision'];write(path,config)
                    if choice.get('required_model_profile')!='qwen7b-reviewed-cpu-v1':
                        raise RuntimeError('Missing review model profile')
                    if not args.review_model_7b:
                        denied=subprocess.run([target/'debug/examples/local-agent',path,'start'],capture_output=True,text=True)
                        if denied.returncode==0 or 'Forbidden' not in denied.stderr:raise RuntimeError('Unqualified model was admitted')
                        with sqlite3.connect(config['journal']) as db:
                            if db.execute('SELECT count(*) FROM runtime_runs').fetchone()[0]:raise RuntimeError('Admission rejection created a Run')
                        result['unqualified_review_denied']=True
                    else:
                        review=invoke('start')
                        review=invoke('step')
                        if review['phase']!='tools_pending' or len(review['pending'])!=1:raise RuntimeError('Review lacked an approved source read')
                        item=review['pending'][0]
                        if item['request']['tool']!='read_file' or item['request']['arguments'].get('path')!='invoice.py':raise RuntimeError('Unexpected review source selection')
                        invoke('step',expect_error=True)
                        invoke('approve',item['operation_id']);review=invoke('step')
                        if review['phase']=='ready':review=invoke('step')
                        if review['phase']!='completed':
                            raise RuntimeError('Code review ended in '+review['phase']+' ('+str(review.get('failure'))+'); original invocation retained')
                        text=(review.get('final_text') or '').lower()
                        if (review['phase']!='completed' or 'quantity' not in text or
                            not any(term in text for term in ('multipl','unit_price * quantity','quantity * unit_price'))):
                            raise RuntimeError('Report did not identify the arithmetic correction from the source')
                        refs=review.get('source_references',[])
                        if len(refs)!=1 or (refs[0]['path'],refs[0]['sha256'],refs[0]['start_byte'],refs[0]['end_byte'])!=(
                               'invoice.py',before_digest,'0',str(source.stat().st_size)):raise RuntimeError('Report lacked exact source provenance')
                        if status()!=before_status or digest(source)!=before_digest or invoke('show')!=review:raise RuntimeError('Review changed repository files or lost its report on reopen')
                        result['code_review']={'pin':choice['pin'],'verified_citation':refs[0],'report':review['final_text'],
                                               'source_unchanged':True,'repository_status_unchanged':True,'explicit_read_approval':True}
                    config=original;write(path,config)
                if args.verify_skills:
                    if args.required_tool!='read_file':raise ValueError('Real Skills check uses the read-file fixture')
                    catalog={row['pin']['id']:row for row in invoke('skills')}
                    summary=catalog['orange.text-summary'];qa=catalog['orange.source-question']
                    if summary['tools'] or summary['enabled'] or set(qa['tools'])!={'read_file','search_text'}:raise ValueError('Unexpected bundled grants')
                    if args.verify_local_package:
                        manifest={'id':'local.delivery-report','version':'1.0.0','name':'Delivery summary','scenario':'AU-02',
                                  'instruction':'Summarize the delivery note in one sentence. Preserve all dates and quantities.','tools':[]}
                        review=invoke('review-skill',input_json=manifest)
                        if review['installed'] or review['template']!=manifest:raise ValueError('Review changed the document or installed it')
                        installed=invoke('install-skill',review['pin']['digest'],'0',input_json=manifest)
                        if installed['installation_revision']!=1:raise ValueError('Installation revision missing')
                        summary=next(s for s in invoke('skills') if s['pin']==review['pin'])
                        if summary['enabled']:raise ValueError('Install activated the package')
                    original=json.loads(json.dumps(config))
                    config['skill']=summary['pin'];config['run']['run_id']=uuid.uuid4().hex
                    config['prompt']='The delivery will arrive Friday. It contains 37 crates of oranges.'
                    write(path,config);activation=invoke('enable-skill','0')
                    if activation['revision']!=1:raise ValueError('Expected original activation')
                    if args.verify_local_package:
                        config['skill_activation_revision']=activation['revision'];write(path,config)
                    before=invoke('start')
                    if before['phase']!='ready' or invoke('skill-binding')!=summary['pin']:raise ValueError('Run lacks its original skill binding')
                    response=invoke('step')
                    answer=(response.get('final_text') or '').lower()
                    if response['phase']!='completed' or 'friday' not in answer or '37' not in answer:raise ValueError('Real summary lost the delivery day or quantity')
                    with sqlite3.connect(config['journal']) as db:
                        request=json.loads(db.execute('SELECT request FROM runtime_invocations WHERE run_id=?',(config['run']['run_id'],)).fetchone()[0])
                        if request['tools'] or request['messages'][0]['role']!='system' or request['messages'][-1]['content']!=config['prompt']:raise ValueError('Incorrect skill authority or separated input')
                    if invoke('disable-skill','1')['revision']!=2:raise ValueError('Disable did not advance activation')
                    if args.verify_local_package:
                        if invoke('uninstall-skill','1','2')['installation_revision']!=2:raise ValueError('Uninstall revision missing')
                        if invoke('skill-binding')!=summary['pin'] or any(s['pin']==summary['pin'] for s in invoke('skills')):raise ValueError('Uninstall lost history or left an installed version')
                        result['reviewed_local_package']={'pin':summary['pin'],'retained_historical_binding':True,'explicit_install_and_activation':True}
                    config=original;config['skill']=qa['pin'];config['verbatim_read_path']='proof.txt';write(path,config)
                    invoke('enable-skill','0')
                    result['skills']={'actual_summary':True,'summary_pin':summary['pin'],'qa_pin':qa['pin'],'summary_tools':0,'day_and_quantity_preserved':True}
                host_case=None
                if args.host_protocol:
                    from host_protocol_acceptance import HostCase
                    from codex_reference_peer import LiveReference
                    peer=LiveReference(ROOT,args.reference_codex_volume,args.reference_docker_context) if args.reference_codex_volume else None
                    if peer:stack.callback(peer.close)
                    host_case=HostCase(invoke,config,path,write,reference=args.reference_rig_binary,reference_sha=args.reference_rig_sha256,peer=peer,queue_input=args.host_queued_input,tool_view=args.host_tool_view,pause=args.host_pause)
                    view=host_case.begin()
                    if peer:peer.begin()
                else:view=invoke('start')
                result['phases'].append(view['phase'])
                current_checkpoint=None
                def capture_checkpoint():
                    nonlocal current_checkpoint
                    previous=current_checkpoint
                    key=str(uuid.uuid4());parent=[previous["checkpoint_id"]] if previous else []
                    saved=invoke("checkpoint-save",key,*parent)
                    assert saved==invoke("checkpoint-save",key,*parent)==invoke("checkpoint-head")
                    assert saved["parent_checkpoint_id"]==(previous["checkpoint_id"] if previous else None)
                    assert saved["depth"]==(previous["depth"]+1 if previous else 1)
                    assert saved["snapshot"]["schema_version"]==1 and saved["snapshot"]["projection_version"]==1
                    assert saved["snapshot"]["journal_schema_version"]>=37 and len(saved["snapshot"]["template_hash"])==64
                    assert saved==invoke("checkpoint-verify",key)
                    current_checkpoint=saved
                if args.checkpoint_lineage:
                    assert invoke("checkpoint-head") is None
                    capture_checkpoint()
                def committed_tool_results(tool):
                    database=sqlite3.connect(state/'journal.sqlite')
                    try:
                        database.execute('PRAGMA query_only=ON')
                        return [json.loads(row[0]) for row in database.execute('SELECT result_json FROM operations WHERE tool_version=? AND state=? AND result_json IS NOT NULL',(tool+'.v1','succeeded'))]
                    finally:database.close()
                seen=set();negative=False
                for _ in range(16):
                    if view['phase']=='completed':break
                    if view['phase']=='awaiting_user':
                        if args.required_tool!='ask_user' or result.get('user_answers',0):raise RuntimeError('Unexpected extra question group')
                        question=view['user_question']
                        if len(question['questions'])!=1 or view['pending']:raise RuntimeError('Mixed question/tool authority')
                        if invoke('step')['user_question']!=question:raise RuntimeError('Waiting question changed or redispatched')
                        invoke('approve',question['question_id'],expect_error=True)
                        answer={'question_id':question['question_id'],'argument_digest':question['argument_digest'],'answers':['proof.txt']}
                        view=invoke('answer',input_json=answer)
                        if view['phase']!='ready' or invoke('answer',input_json=answer)!=view:raise RuntimeError('Reply did not commit exactly once')
                        database=sqlite3.connect(state/'journal.sqlite')
                        try:
                            database.execute('PRAGMA query_only=ON')
                            if database.execute('SELECT count(*) FROM approvals').fetchone()[0]!=0:raise RuntimeError('User answer incorrectly granted authority')
                        finally:database.close()
                        result['user_answers']=1;result['answer_did_not_approve_tools']=True;result['observed_tools'].append('ask_user');result['phases'].append(view['phase']);continue
                    if view['phase'] not in ['ready','tools_pending']:raise RuntimeError('Agent entered non-executable phase: '+str(view))
                    pending=view.get('pending',[])
                    if pending:
                        if not negative:
                            if args.checkpoint_lineage:invoke('step-from-checkpoint',current_checkpoint["checkpoint_id"],expect_error=True)
                            else:invoke('step',expect_error=True)
                            negative=True
                        for item in pending:
                            request=item['request'];tool=request['tool'];arguments=request['arguments']
                            if tool=='read_file':
                                if arguments.get('path')!='proof.txt' or args.required_tool=='search_text' or (args.required_tool=='ask_user' and result.get('user_answers')!=1):raise RuntimeError('Unexpected read target/tool; approval refused')
                                if args.required_tool=='search_files' and not committed_tool_results('search_files'):raise RuntimeError('Required filename search was bypassed')
                            elif tool=='list_directory' and args.required_tool!='ask_user':
                                if arguments.get('path','') not in ['','.']:raise RuntimeError('Unexpected directory; approval refused')
                            elif tool=='search_files' and args.required_tool=='search_files':
                                if arguments.get('path')!='.' or arguments.get('glob')!='proof.txt':raise RuntimeError('Unexpected filename search scope; approval refused')
                            elif tool=='search_text' and args.required_tool=='search_text':
                                if arguments.get('path')!='.' or arguments.get('query')!='ORANGE_EVIDENCE_' or arguments.get('regular_expression',False):raise RuntimeError('Unexpected text search scope; approval refused')
                            else:raise RuntimeError('Unexpected capability; approval refused')
                            if item['operation_id'] not in seen:
                                if host_case:host_case.authorize(item)
                                else:invoke('approve',item['operation_id'])
                                seen.add(item['operation_id']);result['approved_operations']+=1;result['observed_tools'].append(tool)
                        if args.checkpoint_lineage:
                            unapproved=current_checkpoint
                            before_append=invoke("checkpoint-history","1")
                            assert before_append["anchor"]["checkpoint_id"]==unapproved["checkpoint_id"] and before_append["next_cursor"]

                            invoke("checkpoint-verify",unapproved["checkpoint_id"],expected_denial="Stale")
                            capture_checkpoint()
                            continued=invoke("checkpoint-history","1","--cursor",input_json=before_append["next_cursor"])
                            assert continued["anchor"]==before_append["anchor"] and continued["checkpoints"][0]["checkpoint_id"]==unapproved["parent_checkpoint_id"]
                            assert invoke("checkpoint-get",unapproved["checkpoint_id"])==unapproved
                            result["history_cursor_survived_append"]=True
                            assert unapproved["snapshot"]["steps"]==current_checkpoint["snapshot"]["steps"]
                            assert unapproved["snapshot"]["invocations"]==current_checkpoint["snapshot"]["invocations"]
                            assert [p["operation_id"] for p in unapproved["snapshot"]["pending_approvals"]]==[p["operation_id"] for p in current_checkpoint["snapshot"]["pending_approvals"]]
                            assert all(p["approval_recorded"] for p in current_checkpoint["snapshot"]["pending_approvals"])
                            invoke('step-from-checkpoint',unapproved["checkpoint_id"],expected_denial='Conflict')
                    if args.checkpoint_lineage:
                        view=invoke('step-from-checkpoint',current_checkpoint["checkpoint_id"]);capture_checkpoint()
                    else:view=invoke('step')
                    if host_case and host_case.peer:host_case.deliver_committed_result()

                    result['phases'].append(view['phase'])
                result['final_phase']=view['phase'];result['sentinel_matched']=sentinel in (view.get('final_text') or '')
                if view['phase']!='completed' or not result['sentinel_matched'] or not negative or not seen or args.required_tool not in result['observed_tools']:raise RuntimeError('Real model/tool/file evidence did not complete; no substitute response used')
                if args.verify_skills:
                    references=view.get('source_references',[])
                    proof=workspace/'proof.txt'
                    if not any(v['path']=='proof.txt' and v['sha256']==digest(proof) and int(v['start_byte'])==0 and int(v['end_byte'])==proof.stat().st_size for v in references):
                        raise RuntimeError('Host did not bind the final answer to the actual authorized read')
                    result['skills']['verified_source_references']=len(references)
                    with sqlite3.connect(state/'journal.sqlite') as db:
                        run=config['run']['run_id']
                        answer,=db.execute("SELECT body FROM responses r JOIN runtime_invocations i USING(invocation) WHERE i.run_id=? ORDER BY i.ordinal DESC LIMIT 1",(run,)).fetchone()
                        count,=db.execute("SELECT count(*) FROM events WHERE run_id=? AND kind='model.quotation_mismatch'",(run,)).fetchone()
                        retries,=db.execute("SELECT count(*) FROM events WHERE run_id=? AND kind='model.quotation_retry_dispatched'",(run,)).fetchone()
                    if retries!=count or json.loads(answer)['text']!=view['final_text'] or sentinel not in view['final_text'].splitlines():
                        raise RuntimeError('Final quotation is not the exact observed model candidate')
                    result['skills']['verified_verbatim_model_answer']=True
                    result['skills']['quotation_corrections']=count
                if args.required_tool=='ask_user':
                    database=sqlite3.connect(state/'journal.sqlite')
                    try:
                        database.execute('PRAGMA query_only=ON')
                        replies=database.execute("SELECT answers FROM runtime_questions WHERE state='answered'").fetchall()
                        if len(replies)!=1 or json.loads(replies[0][0])!=['proof.txt']:raise RuntimeError('Missing original committed user answer')
                    finally:database.close()
                required_result='read_file' if args.required_tool=='ask_user' else args.required_tool
                committed=committed_tool_results(required_result)
                if not committed:raise RuntimeError('Required tool never committed an actual successful result')
                for value in committed:
                    if value.get('kind')!=required_result:raise RuntimeError('Wrong committed tool result type')
                    data=value['data']
                    if args.required_tool=='search_files' and (data['paths']!=['proof.txt'] or data['truncated']):raise RuntimeError('Filename search did not locate the exact fixture')
                    if args.required_tool=='search_text':
                        matches=data['matches']
                        expected=hashlib.sha256((sentinel+'\n').encode()).hexdigest()
                        if data['truncated'] or len(matches)!=1 or matches[0]['path']!='proof.txt' or matches[0]['sha256']!=expected or matches[0]['excerpt']!=sentinel:raise RuntimeError('Text search did not return the actual versioned fixture line')
                result['required_tool_result_verified']=True
                if args.checkpoint_lineage:
                    assert current_checkpoint["snapshot"]["phase"]=="completed"
                    page=invoke("checkpoint-history","2")
                    anchor=page["anchor"];ids=[]
                    while True:
                        assert page["anchor"]==anchor
                        for old in page["checkpoints"]:
                            assert invoke("checkpoint-get",old["checkpoint_id"])==old
                            ids.append(old["checkpoint_id"])
                        cursor=page["next_cursor"]
                        if not cursor:break
                        page=invoke("checkpoint-history","2","--cursor",input_json=cursor)
                    assert len(set(ids))==len(ids)==current_checkpoint["depth"] and ids[0]==current_checkpoint["checkpoint_id"]
                    invoke("checkpoint-verify",ids[-1],expected_denial="Conflict")
                    result["history_receipts"]=len(ids)
                    result["checkpoint_lineage"]={"head":current_checkpoint["checkpoint_id"],"depth":current_checkpoint["depth"],
                            "source_archive_sha256":args.checkpoint_sha256,"same_iteration_approval":True,"old_parent_refused":True,"format":current_checkpoint["snapshot"]["schema_version"]}
                def evidence_counts():
                    db=sqlite3.connect(state/'journal.sqlite')
                    try:
                        db.execute('PRAGMA query_only=ON')
                        return {'model_invocations':db.execute('SELECT count(*) FROM runtime_invocations').fetchone()[0],
                                'operations':db.execute('SELECT count(*) FROM operations').fetchone()[0],
                                'committed_results':db.execute('SELECT count(*) FROM operations WHERE result_json IS NOT NULL').fetchone()[0]}
                    finally:db.close()
                before=evidence_counts();restored=invoke('show');again=invoke('step');after=evidence_counts()
                if restored!=view or again!=view or before!=after or before['committed_results']<1:raise RuntimeError('Completed recovery changed effects or lost committed evidence')
                result.update(before);result['preapproval_rejected']=True;result['reopen_no_replay']=True
                if host_case:result["host_protocol"]=host_case.finish()
                if args.loop_matrix:
                    from loop_model_tasks import exercise,TaskFailures
                    try:
                        result["loop_matrix"]=exercise(config,write,path,invoke,target/"debug/examples/local-agent",Path(config["workspace"]),loop_corpus,args.keep_pair_tool_view)
                    except TaskFailures as error:
                        result["loop_matrix_observed"]=error.cases
                        raise
                if args.checkpoint_fork:
                    from checkpoint_fork_acceptance import verify_fork
                    result['checkpoint_fork']=verify_fork(invoke,write,path,config,unapproved,anchor,sentinel,seen)
                if args.scheduled_summary:
                    from schedule_model_acceptance import verify_schedule
                    result["scheduled_summary"]=verify_schedule(invoke,write,path,config,target/"debug/examples/local-agent",host)
                result['passed']=True
            except Exception as error:
                result['failure']=str(error)[:1600]
                if (state/'journal.sqlite').is_file():
                    snapshot=REPORT/('failure-'+uuid.uuid4().hex)
                    try:
                        # CLI writers have exited. Preserve database and WAL
                        # together; diagnostics must not hide the original error.
                        shutil.copytree(state,snapshot,symlinks=True,ignore=shutil.ignore_patterns('agent.json'))
                        result['fixture_journal_snapshot']=str(snapshot.relative_to(ROOT))
                    except OSError as snapshot_error:
                        result['snapshot_error_kind']=type(snapshot_error).__name__
                raise
            finally:
                if host.stdin:host.stdin.close()
                host.wait(timeout=15)
                record_path=runtime/'process.json'
                result['model_stopped']=record_path.is_file() and json.loads(record_path.read_text())['phase']=='stopped'
                result['passed']=result['passed'] and result['model_stopped']
                write(REPORT/('report-'+test_run_id+'.json'),result)
                write(REPORT/'last-report.json',result)
                if not result['model_stopped']:raise RuntimeError('Actual model cleanup unconfirmed')
    return result

if __name__=='__main__':
    REPORT.mkdir(parents=True,exist_ok=True,mode=0o700)
    with (REPORT/'acceptance.lock').open('a') as guard:
        fcntl.flock(guard,fcntl.LOCK_EX|fcntl.LOCK_NB)
        with ExitStack() as stack:print(json.dumps(main(stack)))
