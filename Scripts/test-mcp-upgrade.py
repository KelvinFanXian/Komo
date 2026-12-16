"""Run after build-app.sh on macOS. Never launch the desktop app or send SQL."""
import json
from pathlib import Path
import plistlib
import select
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / ".build/app/Komo.app"
INFO = "Contents/Info.plist"


def copy_version(app, version, *, identifier=None):
    shutil.copytree(SOURCE, app)
    info = plistlib.loads((app / INFO).read_bytes())
    info["CFBundleShortVersionString"] = version
    if identifier:
        info["CFBundleIdentifier"] = identifier
    (app / INFO).write_bytes(plistlib.dumps(info))
    subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)


def exchange(mcp, *messages):
    data = b"".join(json.dumps(dict(jsonrpc="2.0", **msg)).encode() + b"\n" for msg in messages)
    mcp.stdin.write(data)
    replies = []
    for msg in messages:
        if "id" not in msg:
            continue
        if not select.select([mcp.stdout], [], [], 5)[0]:
            raise TimeoutError("missing response")
        reply = json.loads(mcp.stdout.readline())
        assert reply["id"] == msg["id"], reply
        replies.append(reply["result"])
    return replies


def test_upgrade(root):
    app = root / "Komo.app"
    copy_version(app, "1.0.0")
    version = plistlib.loads((SOURCE / INFO).read_bytes())["CFBundleShortVersionString"]
    with subprocess.Popen([app / "Contents/MacOS/Komo", "mcp", "stdio"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0) as mcp:
        try:
            hello = dict(id=1, method="initialize")
            assert exchange(mcp, hello)[0]["serverInfo"]["version"] == "1.0.0"
            subprocess.run(["swift", ROOT / "Scripts/install-app.swift", root], check=True, timeout=60)
            # The first request after replacement and any pipelined requests must survive.
            replies = exchange(mcp, dict(id=2, method="tools/list"), dict(method="notifications/initialized"),
                               dict(id=3, method="ping"), hello)
            assert {item["name"] for item in replies[0]["tools"]} == {
                "database_read", "database_probe", "database_write", "database_ddl", "program_check", "program_run"
            } and replies[1] == {}
            assert replies[2]["serverInfo"]["version"] == version
            guidance = replies[2]["instructions"]
            for phrase in ("固定脚本项目", "升级 Komo", "创建「程序」许可", "拒绝后切换通道"):
                assert phrase in guidance, phrase
            descriptions = {item["name"]: item["description"] for item in replies[0]["tools"]}
            assert "sourceIndex" in descriptions["program_check"]
            assert "program_check" in descriptions["program_run"]
            assert "EXCLUDED" in descriptions["database_write"]
            assert "ALTER SEQUENCE" in descriptions["database_ddl"]
            # No calls may be forwarded while a bundle is missing, invalid or misidentified.
            call = dict(id=4, method="tools/call", params=dict(name="database_read",
                        arguments=dict(connection="fixture", purpose="check", sql="")))
            app.rename(root / "previous.app")
            assert exchange(mcp, call)[0]["structuredContent"]["decision"] == "mcp_update_failed"
            copy_version(app, "2.0.0", identifier="invalid.example")
            assert exchange(mcp, call)[0]["structuredContent"]["decision"] == "mcp_update_failed"
            app.rename(root / "other.app")
            copy_version(app, "3.0.0")
            (app / "Contents/Resources/AGENT_SETUP.md").write_text("damaged")
            assert exchange(mcp, call)[0]["structuredContent"]["decision"] == "mcp_update_failed"
            app.rename(root / "damaged.app")
            copy_version(app, "4.0.0")
            assert exchange(mcp, hello)[0]["serverInfo"]["version"] == "4.0.0"
            mcp.stdin.close()
            assert mcp.wait(timeout=5) == 0
        finally:
            if mcp.poll() is None:
                mcp.kill()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        test_upgrade(Path(directory))
    print("MCP upgrade checks passed")
