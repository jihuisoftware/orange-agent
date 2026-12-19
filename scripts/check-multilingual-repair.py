"""Exercise the published stringmetrics sources against the unchanged build 97 problem."""
import argparse
import hashlib
import itertools
import json
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

from environment import tool_environment
from project_review_case import review

PIN='7b3c8667cd96245cbb600b8dec5680a7319edd719c5aa2b5d23c6bff94f39765'
TASK=('Fix multilingual spell checking. Count Unicode scalar values instead of UTF-8 bytes for every '
      'string edit distance, including limited and weighted variants. Preserve iterator APIs, weights '
      'and limits. When splitting words, remove punctuation before trimming hyphens and apostrophes '
      'at the ends. Keep hyphens and apostrophes inside words.')
CASE=Path(__file__).parent/'project_cases/multilingual.rs'


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inventory(root):
    return {f.relative_to(root).as_posix():digest(f) for f in root.rglob('*')
            if f.is_file() and f.name!='orange-project.json'}


def setup(crate,root):
    assert not crate.is_symlink() and digest(crate)==PIN
    root.mkdir(mode=0o700)
    with tarfile.open(crate) as source:
        for member in source:
            name=member.name.removeprefix('stringmetrics-2.2.2/')
            if not (name.startswith('src/') or name in ('Cargo.toml','LICENSE')):
                continue
            assert member.isfile() and member.size<=131072 and '..' not in name
            out=root/name
            out.parent.mkdir(parents=True,exist_ok=True)
            out.write_bytes(source.extractfile(member).read())
    assert len(list((root/'src').rglob('*.rs')))==13
    manifest=root/'Cargo.toml'
    manifest.write_text(manifest.read_text().split('[[bench]]')[0]+'\n[features]\nbench = []\n')
    lock=root/'Cargo.lock'
    lock.write_text('version = 4\n\n[[package]]\nname = "stringmetrics"\nversion = "2.2.2"\n')
    assert digest(manifest)=='7f58d29b74945fe74015cccbef5a08748200acf33693ac760b87ce543ca70dfe'
    assert digest(lock)=='d7d4b7b8318b12c2a5dab81babaf9bf9e96ccf3bc3d2296c8be4b485a686a90e'
    assert digest(CASE)=='364abf863e4e696449ff7ef703d9ef64a07b2a5e7732e9222e82fc09e63343ca'


def distance(a,b,insert,delete,substitute):
    row=[n*insert for n in range(len(b)+1)]
    for i,x in enumerate(a,1):
        new=[i*delete]
        for j,y in enumerate(b,1):
            new.append(min(new[-1]+insert,row[j]+delete,row[j-1]+(0 if x==y else substitute)))
        row=new
    return row[-1]


def independent(path):
    # Expected values are produced only after approval. Compare capped/optional
    # semantics with the unmodified iterator API, including limit boundary cases.
    src=['use stringmetrics::*;',r'''
fn check(a:&str,b:&str,d:u32,w:u32,byte_distance:u32) {
    let costs=LevWeights::new(2,3,4);
    assert_eq!(levenshtein(a,b),d);
    assert_eq!(levenshtein_weight(a,b,100,&costs),w);
    assert_eq!(levenshtein_limit_iter(a.bytes(),b.bytes(),100),byte_distance);
    for limit in [0,1,2,d,w,100] {
        assert_eq!(levenshtein_limit(a,b,limit),levenshtein_limit_iter(a.chars(),b.chars(),limit));
        assert_eq!(try_levenshtein(a,b,limit),try_levenshtein_iter(a.chars(),b.chars(),limit));
        assert_eq!(levenshtein_weight(a,b,limit,&costs),levenshtein_weight_iter(a.chars(),b.chars(),limit,&costs));
        assert_eq!(try_levenshtein_weight(a,b,limit,&costs),try_levenshtein_weight_iter(a.chars(),b.chars(),limit,&costs));
    }
}
''']
    def lit(s):
        return json.dumps(s,ensure_ascii=False)
    def test(expr):
        src.append('#[test] fn check_'+str(len(src))+'(){'+expr+'}')
    samples=['','a','ää','é','e\u0301','上海','上a','🙂','a🙂b','🍊🍊','東京','💻\u200d🎨']
    for a,b in itertools.product(samples,repeat=2):
        args=[lit(a),lit(b),distance(a,b,1,1,1),distance(a,b,2,3,4),distance(a.encode(),b.encode(),1,1,1)]
        test('check('+','.join(map(str,args))+');')
    drop=str.maketrans('', '', '()," .;:?![]')
    for prefix,suffix,word in itertools.product(['(-',"[\'",'--',''],['-!)',"']", '-',''],["e-mail","l'été",'字','--']):
        raw=prefix+word+suffix+' \t !--!  👋-hello'
        tokens=[s.translate(drop).strip("-'") for s in raw.split()]
        want=','.join(lit(t) for t in tokens if t)
        test('assert_eq!(tokenizers::split_whitespace_remove_punc('+lit(raw)+').collect::<Vec<_>>(),['+want+']);')
    path.write_text('\n'.join(src))
    return len(src)-2


def run(args,base):
    root=base/'library'
    setup(args.crate,root)
    home=base/'home'
    home.mkdir(mode=0o700)
    env,tools=tool_environment()
    runtime=args.runtime.resolve(strict=True)
    binary=args.binary.resolve(strict=True)
    env.update(HOME=str(home),ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_EXPORT_REPORT='1',
               ORANGE_CRATE_DIR=str(args.crate.parent.resolve()),
               ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    def call(action,*values,project=root,expected=0):
        r=subprocess.run([binary,action,project,*values],cwd=base,input=TASK+'\n',env=env,
                         text=True,capture_output=True,timeout=390)
        if r.returncode!=expected:
            print(r.stdout[-1280:],r.stderr[-400:],flush=True)
            raise RuntimeError((action,r.returncode))
        if expected!=2:return json.loads((project/'orange-project.json').read_bytes())
    clean=inventory(root)
    original=call('check')['baseline']
    assert (original['passed'],original['failed'])==(26,0) and inventory(root)==clean
    (root/'tests').mkdir()
    shutil.copyfile(CASE,root/'tests/multilingual.rs')
    before=inventory(root)
    baseline=call('check',expected=1)['baseline']
    assert (baseline['passed'],baseline['failed'])==(26,6)
    proposal=call('code')
    assert inventory(root)==before and proposal['phase']=='proposed'
    assert (proposal['verified']['passed'],proposal['verified']['failed'])==(32,0)
    trace=proposal['coding']
    steps=trace['steps']
    assert trace['goal']==TASK and all(t['method']=='model_text' and t['symbol'] not in TASK and t['path'] not in TASK for t in steps)
    useful=[t for t in steps if t['state'] in ('improved','verified')]
    assert [t['passed'] for t in useful]==[27,28,29,30,31,32] and useful[-1]['state']=='verified'
    symbols=sorted({t['symbol'] for t in useful})
    assert symbols==sorted(['levenshtein','levenshtein_limit','try_levenshtein','levenshtein_weight',
                            'try_levenshtein_weight','split_whitespace_remove_punc'])
    print('MULTILINGUAL original=26 failed=6 improved=27,28,29,30,31,32',flush=True)
    call('apply','0'*64,expected=2)
    assert inventory(root)==before
    other=root/'src/algorithms/lev_impl/structures.rs'
    data=other.read_bytes()
    other.write_bytes(data+b'\n// developer edit\n')
    drift=inventory(root)
    call('apply',proposal['receipt'],expected=2)
    assert inventory(root)==drift
    other.write_bytes(data)
    applied=call('apply',proposal['receipt'])
    assert applied['phase']=='applied'
    after=inventory(root)
    paths=sorted(k for k in before if before[k]!=after[k])
    assert before.keys()==after.keys() and paths==['src/algorithms/lev_impl.rs','src/tokenizers/main.rs']
    call('apply',proposal['receipt'],expected=2)
    assert inventory(root)==after
    oracle=base/'independent'
    shutil.copytree(root,oracle,ignore=shutil.ignore_patterns('orange-project.json'))
    count=independent(oracle/'tests/oracle.rs')
    assert count==208
    check=call('check',project=oracle)['baseline']
    assert (check['passed'],check['failed'])==(32+count,0)
    undone=call('rollback',applied['receipt'])
    assert undone['phase']=='reverted' and undone['verified']['failed']==6 and inventory(root)==before
    print('ORACLE scalarPairs=144 punctuation=64 replayDenied=true staleDenied=true reverted=true',flush=True)
    if args.bridge:
        review(binary,root,args.bridge,env,tools,TASK,after,external=dict(
            passed=26,failed=6,total=32,paths=paths,symbols=symbols,assertion='tests/multilingual.rs'))
    print(json.dumps(dict(crate='stringmetrics-2.2.2',source=PIN,goal=TASK,runner=digest(binary),
        bridge=digest(args.bridge) if args.bridge else None,model=trace['model_sha256'],steps=steps,
        before=before,after=after,upstream=26,reproductions=6,passing=32,independent=count,
        stale_denied=True,replay_denied=True,wrong_approval_denied=True,rolled_back=True,unseen=False),ensure_ascii=False))


if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser()
    for name in ('binary','crate','runtime'):parser.add_argument('--'+name,required=True,type=Path)
    parser.add_argument('--bridge',type=Path)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-scalar-') as folder:
        run(parser.parse_args(),Path(folder))
