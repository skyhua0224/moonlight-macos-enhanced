from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2] / 'Limelight/macOS/ViewControllers'
source = (root / 'DeckApps.swift').read_text()
host = source[source.index('@Published var host: DeckHost?'):source.index('@Published var apps:')]
launch = source[source.index('@Published var launching'):source.index('@Published var sort:')]
fixture = '''import Foundation
import Combine
struct DeckHost { let id: String }
final class Model {
  var cachedLibrary: Int?
''' + host + launch + '''
}
let model = Model()
model.host = DeckHost(id: "A")
precondition(LaunchGateShared.claim("A"))
model.launching = true
model.host = DeckHost(id: "B")
guard !model.launching else { print("B inherited A's launch"); exit(1) }
model.host = DeckHost(id: "A")
precondition(model.launching)
'''
with tempfile.TemporaryDirectory() as temp:
    main = Path(temp) / 'main.swift'
    main.write_text(fixture)
    subprocess.run(['xcrun', 'swiftc', root / 'NetworkQuiet.swift', main, '-o', 'test'], cwd=temp, check=True)
    subprocess.run(['./test'], cwd=temp, check=True)
