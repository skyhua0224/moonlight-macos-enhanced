#!/usr/bin/env python3
"""Production stream callbacks must not keep autoreleased objects on common-c threads."""
import argparse
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--source-ref', help='read production code from this Git revision')
args = parser.parse_args()
root = Path(__file__).resolve().parents[2]
path = 'Limelight/Stream/Connection.m'
source = (subprocess.check_output(['git', 'show', f'{args.source_ref}:{path}'], cwd=root, text=True)
          if args.source_ref else (root / path).read_text())

def function(marker):
    start = source.index(marker)
    i = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += (source[i] == '{') - (source[i] == '}')
        i += 1
    return source[start:i]

# Check the outer scope of each recurring common-c entry point, including callbacks
# registered separately from the callback tables.
lifecycle = {
    'ArInit', 'ArCleanup', 'DrDecoderSetup', 'DrStart', 'DrStop',
    'ClStageStarting', 'ClStageComplete', 'ClStageFailed',
    'ClConnectionStarted', 'ClConnectionTerminated',
}
recurring = ['DrSubmitDecodeUnit', 'ArDecodeAndPlaySample'] + [
    name for name in re.findall(r'^void (Cl\w+)\(', source, re.M)
    if name not in lifecycle
]
callbacks = {name: function(f'{"int" if name == "DrSubmitDecodeUnit" else "void"} {name}(')
             for name in recurring}
callbacks['microphone capture tap'] = function('[input installTapOnBus:')
unpooled = [name for name, body in callbacks.items()
            if not body.split('{', 1)[1].lstrip().startswith('@autoreleasepool {')]
if unpooled:
    print('Callbacks without an autorelease pool: ' + ', '.join(unpooled), file=sys.stderr)

declarations = '\n'.join(re.findall(r'^static .*\bgConnectionMap(?:Queue|QueueKey|Lock)?\b.*;$', source, re.M))
code = '\n\n'.join([declarations] + [function(m) for m in [
    'static void EnsureConnectionMap(', 'static void RegisterConnection(', 'static void UnregisterConnection(',
    'static Connection* ConnectionForContext(', 'static Connection* CurrentConnection(',
    'static VideoDecoderRenderer* ConnectionGetRendererSnapshot(',
    'static id<ConnectionCallbacks> ConnectionGetCallbacksSnapshot(',
    'int DrSubmitDecodeUnit(', 'void ClConnectionStatusUpdate(', 'void ClLogMessage(',
    'void ClDs5OutputExtension(']])
fixture = Path(__file__).with_name('fixture.m').read_text().replace('// PRODUCTION_CODE', code)
with tempfile.TemporaryDirectory(prefix='moonlight-callback-autorelease-') as temp:
    src = Path(temp) / 'fixture.m'
    exe = Path(temp) / 'fixture'
    src.write_text(fixture)
    subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-fblocks', '-Werror', '-Wno-unused-function',
                    '-framework', 'Foundation', *shlex.split(os.environ.get('EXTRA_CFLAGS', '')),
                    str(src), '-o', str(exe)], check=True)
    result = subprocess.run([str(exe)])
sys.exit(1 if unpooled or result.returncode else 0)
