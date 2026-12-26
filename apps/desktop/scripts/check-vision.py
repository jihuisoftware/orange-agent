"""Native macOS vision exercise with an isolated source copy, test-only assets and no user data."""
import argparse
import json
import os
from pathlib import Path
import runpy
import shutil
import struct
import subprocess
import tempfile
import zlib

from environment import ROOT,tool_environment
from model_bundle import STAGED,verify_bundle,digest
from managed_window_execution import command


def sample(rgb):
    # Minimal deterministic image fixtures, produced without external files or image codecs.
    def chunk(tag,data):
        return struct.pack('>I',len(data))+tag+data+struct.pack('>I',zlib.crc32(tag+data))
    header=struct.pack('>IIBBBBB',384,384,8,2,0,0,0)
    rows=(bytes([0])+bytes(rgb)*384)*384
    return b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',header)+chunk(b'IDAT',zlib.compress(rows))+chunk(b'IEND',b'')


def check(app,weights,live):
    catalog=json.loads((app.parents[1]/'config/vision-model.lock.json').read_bytes())
    dest=app/'assets/vision'
    fixtures=weights.parent/'llama-b74298c109c107494b792c30af4bb8fa0ce1eb2f/tools/mtmd'
    page=fixtures/'test-1.jpeg'
    excerpt=fixtures/'tests/test-1-positive.png'
    if digest(page)!='2dff664c0c8aaea18aff8cbe7e868845b775e90cdd7a0bac98df709b131deaa3' or digest(excerpt)!='02ef128ec125a13f4ebca550fab584d189a794dcc597595b93da3d527593f343':
        raise ValueError('Reference images changed')
    scripts=app.parents[1]/'scripts'
    with tempfile.TemporaryDirectory(dir=app.parents[1]) as tmp:
        test=Path(tmp)/'input'
        subprocess.run(['swiftc','-module-cache-path',str(Path(tmp)/'swift'),app/'macos/Runner/PersonalAttachment.swift',app/'macos/Runner/OfficeReader.swift',
                        scripts/'check-vision-input.swift','-o',test],check=True,timeout=90)
        subprocess.run([test,page,excerpt,dest],check=True,timeout=20)
        ocr=Path(tmp)/'ocr'
        subprocess.run(['swiftc','-warnings-as-errors','-module-cache-path',str(Path(tmp)/'swift'),
                        app/'macos/Runner/PersonalAttachment.swift',app/'macos/Runner/OfficeReader.swift',app/'macos/Runner/LocalImageText.swift',
                        scripts/'check-image-text.swift','-o',ocr],check=True,timeout=90)
        subprocess.run([ocr,'--bilingual',dest/'bilingual.png'],check=True,timeout=120)

    for key in ('model','projector'):
        spec=catalog[key]
        path=weights/spec['file']
        if path.is_symlink() or path.stat().st_size!=spec['bytes'] or digest(path)!=spec['sha256']:
            raise ValueError('Unverified 0.5B vision asset')
        shutil.copyfile(path,dest/(key+'.gguf'))
    for name,color in [('red',[235,10,22]),('blue',[7,42,232]),('green',[3,213,10])]:
        (dest/(name+'.png')).write_bytes(sample(color))
    pub=app/'pubspec.yaml'
    if pub.read_text().count('  assets:\n')!=1:raise ValueError('fixture input')
    pub.write_text(pub.read_text().replace('  assets:\n','  assets:\n    - assets/vision/\n'))
    env,tools=tool_environment()
    base=[tools['flutter'],'--suppress-analytics','--no-version-check']
    command([*base,'pub','get','--offline','--enforce-lockfile'],app,env,100)
    command([*base,'build','macos','--debug','--no-pub'],app,env,1800)
    built,=(app/'build/macos/Build/Products/Debug').glob('*.app')
    for key in ('model','projector'):
        src=built/'Contents/Frameworks/App.framework/Resources/flutter_assets/assets/vision'/(key+'.gguf')
        if digest(src)!=catalog[key]['sha256']:raise ValueError('test weight changed')
    print('VISION_APP',digest(built/'Contents/MacOS/orange_desktop'),flush=True)
    args=[*base,'test','integration_test/managed_vision_test.dart','-d','macos','--no-pub','--reporter','expanded']
    if live:args.append('--dart-define=ORANGE_VISION_LIVE_PROJECTOR=true')
    out=command(args,app,env,600)
    if live and 'VISION_DOWNLOAD source=modelscope projectorVerified=true' not in out:raise RuntimeError('missing download evidence')
    if not all(x in out for x in ('VISION_NATIVE','VISION_UI','VISION_SAMPLE','VISION_BUSY','WEIGHT_NATIVE',
            'VISION_COMPARE originalRetained=true ocrExact=true lines=true cleared=true',
            'VISION_TEXT switched=true bilingual=true noModel=true cleared=true',
            'OCR_UI picker=fixture native=true excerptExact=true assets=0 cleared=true',
            'All tests passed!')):raise RuntimeError('native vision incomplete')


if __name__=='__main__':
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('--weights',type=Path,required=True)
    parser.add_argument('--source-commit')
    parser.add_argument('--live-projector',action='store_true')
    args=parser.parse_args()
    verify_bundle(STAGED)
    checkout=runpy.run_path(str(ROOT/'scripts/check-managed-model.py'))['private_checkout']
    with tempfile.TemporaryDirectory(prefix='oa-vision-host-',dir='/private/tmp') as tmp:
        app,stage=checkout(Path(tmp)/'source',args.source_commit)
        shutil.copytree(STAGED,stage)
        check(app,args.weights.resolve(strict=True),args.live_projector)
