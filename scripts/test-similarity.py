#!/usr/bin/env python3
"""Run just the portable dHash and clustering tests with Swift 6.2."""
import os
import shutil
import sys
from pathlib import Path
from tempfile import NamedTemporaryFile

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "desktop/native/gather-core"
CACHE = ROOT / ".build/similarity-tests"

# Only the generated build directory has this manifest. The app and full core
# suite always use their regular targets, settings and package dependencies.
MANIFEST = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "SimilarityTests", platforms: [.macOS(.v26)], targets: [
    .target(name: "GatherProtocol"),
    .target(name: "GatherAnalysis", dependencies: ["GatherProtocol"]),
    .testTarget(name: "GatherCoreTests", dependencies: ["GatherProtocol", "GatherAnalysis"],
                exclude: ["Fixtures"]),
])
"""


def link(destination, source):
    """Keep source paths stable for incremental builds, including after moving the checkout."""
    source = source.resolve(strict=True)
    destination.parent.mkdir(parents=True, exist_ok=True)
    try:
        destination.symlink_to(os.path.relpath(source, destination.parent))
    except FileExistsError:
        if not destination.is_symlink() or destination.resolve() != source:
            raise


def main():
    if shutil.which("swift") is None:
        sys.exit("error: Swift 6.2 or newer must be on PATH to run the similarity tests")
    tests = CORE / "Tests/GatherCoreTests"
    suite = CACHE / "Tests/GatherCoreTests"
    link(CACHE / "Sources/GatherProtocol/Similarity.swift", CORE / "Sources/GatherProtocol/Protocol/Similarity.swift")
    link(CACHE / "Sources/GatherAnalysis", CORE / "Sources/GatherAnalysis/Similarity")
    link(suite / "Similarity", tests / "Similarity")
    for name in ("ClusterReconciliationTests.swift", "DHashReconciliationTests.swift", "Harness.swift", "Fixtures"):
        link(suite / name, tests / "Reconciliation" / name)
    manifest = CACHE / "Package.swift"
    if not manifest.exists() or manifest.read_text() != MANIFEST:
        with NamedTemporaryFile(mode="w", dir=CACHE, delete=False) as tmp:
            tmp.write(MANIFEST)
        os.replace(tmp.name, manifest)
    os.environ.setdefault("CLANG_MODULE_CACHE_PATH", str(ROOT / ".build/clang-module-cache"))
    os.execvp("swift", [
        "swift", "test", "--package-path", str(CACHE),
        "--cache-path", str(CACHE / "cache"), "--config-path", str(CACHE / "config"),
        "--security-path", str(CACHE / "security"), *sys.argv[1:],
    ])


if __name__ == "__main__":
    main()
