"""Run the local companion against an isolated profile, never a configured endpoint."""
from pathlib import Path
from subprocess import run
import tempfile
import time

from environment import APP, ROOT, tool_environment
from extensions_fixture import companion, serve


def main():
    env, tools = tool_environment()
    lib = ROOT / 'target/debug/liborange_desktop_bridge.dylib'
    if not lib.is_file():
        raise SystemExit('Build the locked desktop bridge first')
    with tempfile.TemporaryDirectory(dir='/private/tmp', prefix='oa-tools-') as directory:
        root = Path(directory)
        receipts = root / 'count'
        receipts.write_text('')

        class Probe(companion['Handler']):
            def finish_response(self, status, payload=None):
                # Count real tool executions. Hold or drop the reply only after
                # the companion has produced its result, not during discovery.
                if payload and 'content' in payload.get('result', {}):
                    with receipts.open('a') as log:
                        log.write('1')
                    if (root / 'drop').exists():
                        self.close_connection = True
                        return
                    deadline = time.monotonic() + 4
                    while (root / 'hold').exists() and time.monotonic() < deadline:
                        time.sleep(.01)
                super().finish_response(status, payload)

        with serve(Probe) as port:
            env.update(ORANGE_GOAL_BRIDGE=str(lib), ORANGE_TOOL_TEST=directory,
                       ORANGE_TOOL_PORT=str(port))
            run([tools['flutter'], '--no-version-check', '--suppress-analytics', 'test',
                 '--no-pub', '--reporter', 'expanded', '--concurrency=1',
                 'acceptance/studio_tools_test.dart'], cwd=APP, env=env, check=True, timeout=150)
        if receipts.read_text() != '1111':
            raise RuntimeError('unexpected dispatch count')
        print('STUDIO_TOOLS local_companion=4 cross_scope=0 replay=0 model=0')


if __name__ == '__main__':
    main()
