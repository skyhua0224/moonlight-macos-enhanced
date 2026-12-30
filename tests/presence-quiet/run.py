from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2] / 'Limelight/macOS/ViewControllers'
source = (root / 'HostPathPresence.swift').read_text()
hooks = source[source.index('    // The Bonjour browser runs'):source.index('    let monitor = NWPathMonitor()')]
policy = source[source.index('  private func reconcileBrowser()'):source.index('    let parameters = NWParameters.tcp')]
fixture = '''import Foundation
final class Browser { func cancel() {} }
final class Presence {
  let queue = DispatchQueue(label: "test")
  var browser: Browser?
  func start() {
''' + hooks + '''
  }
''' + policy + '''
    browser = Browser()
  }
}
let presence = Presence()
presence.start()
func active() -> Bool { presence.queue.sync { presence.browser != nil } }
precondition(active())
NetworkQuiet.beginStream("A")
guard !active() else { print("browser still active"); exit(1) }
NetworkQuiet.beginStream("B")
NetworkQuiet.end("A")
precondition(!active())
NetworkQuiet.end("B")
Thread.sleep(forTimeInterval: NetworkQuiet.idleSettle + 1)
precondition(active())
'''
with tempfile.TemporaryDirectory() as temp:
    main = Path(temp) / 'main.swift'
    main.write_text(fixture)
    subprocess.run(['xcrun', 'swiftc', root / 'NetworkQuiet.swift', main, '-o', 'test'], cwd=temp, check=True)
    subprocess.run(['./test'], cwd=temp, check=True)
