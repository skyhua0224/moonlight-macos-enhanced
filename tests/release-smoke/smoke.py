"""Run only on a disposable hosted runner. Never archive the raw client log."""
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread

from host import Peer, listener


def run(binary, directory, log):
    peer = Peer(directory)
    with listener(peer, False) as plain, listener(peer, True) as secure:
        for server in (plain, secure):
            Thread(target=server.serve_forever, daemon=True).start()
        try:
            result = subprocess.run([binary], env=dict(os.environ, SMOKE_DIR=str(directory)),
                                    timeout=90, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            code = result.returncode
        except subprocess.TimeoutExpired:
            code = 124
        finally:
            plain.shutdown()
            secure.shutdown()
        stages = ('hosts', 'settings', 'discovery', 'paired', 'applist')
        passed = [name for name in stages if (directory / name).is_file()]
        print('client:', *passed, 'peer:', peer.stage, 'exit:', code, file=log)
        return code or int(peer.stage != 'complete' or len(passed) != len(stages))


if __name__ == '__main__':
    if os.environ.get('GITHUB_ACTIONS') != 'true' or os.environ.get('RUNNER_ENVIRONMENT') != 'github-hosted':
        sys.exit('Disposable hosted runner required')
    with TemporaryDirectory() as scratch, open(sys.argv[2], 'w') as output:
        sys.exit(run(sys.argv[1], Path(scratch), output))
