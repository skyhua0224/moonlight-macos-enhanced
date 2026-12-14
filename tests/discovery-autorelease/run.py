"""Exercise the real discovery operation loop without networking or sleeps."""
import argparse
from pathlib import Path
import re
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--source-ref", help="Use the discovery loop from this Git revision")
args = parser.parse_args()
root = Path(__file__).resolve().parents[2]
path = "Limelight/Network/DiscoveryWorker.m"
source = (
    subprocess.check_output(["git", "show", f"{args.source_ref}:{path}"], cwd=root, text=True)
    if args.source_ref else (root / path).read_text()
)
main = re.search(r"^- \(void\)main \{.*?^\}", source, re.M | re.S).group()
source = Path(__file__).with_name("fixture.m").read_text().replace("__MAIN__", main)
with tempfile.TemporaryDirectory(prefix="mle-discovery-autorelease-") as directory:
    fixture = Path(directory) / "fixture.m"
    executable = Path(directory) / "fixture"
    fixture.write_text(source)
    subprocess.run(["xcrun", "clang", "-Werror", str(fixture), "-framework", "Foundation",
                    "-o", str(executable)], check=True)
    result = subprocess.run([str(executable)], timeout=15)
sys.exit(result.returncode)
