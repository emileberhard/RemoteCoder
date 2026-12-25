import re
from collections.abc import Callable
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
NON_CODE = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"')


def code_only(source: str) -> str:
    return NON_CODE.sub(lambda match: "\n" * match.group().count("\n"), source)


SOURCE_ROOTS = (
    "Core/Sources",
    "Core/Tests",
    "RemoteCoder",
    "RemoteCoderLiveActivities",
    "RemoteCoderLocationPushService",
    "RemoteCoderNotificationService",
    "RemoteCoderShareExtension",
    "RemoteCoderMacTests",
    "RemoteCoderTestSupport",
    "RemoteCoderTests",
    "Shared",
)


def source_files(root: Path) -> list[Path]:
    return sorted(
        path.relative_to(root)
        for name in SOURCE_ROOTS
        for path in (root / name).rglob("*.swift")
    )


def run_lint(check: Callable[[Path, str], list[str]], success: str) -> int:
    findings = [
        finding
        for path in source_files(ROOT)
        for finding in check(path, (ROOT / path).read_text())
    ]
    if findings:
        print("\n".join(findings))
        return 1
    print(success)
    return 0
