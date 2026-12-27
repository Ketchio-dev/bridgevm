"""Use the MCP SDK and the real control socket; no VM, firmware or guest media."""
import asyncio
from pathlib import Path
import struct
import sys
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch

from mcp import Client
from mcp.client.stdio import StdioServerParameters

from desktop_control import Console


SERVER = Path(__file__).resolve().with_name("desktop_mcp.py")


class DesktopMCP(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="b.", dir="/tmp")  # Darwin limits socket paths to 103 bytes.
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name)
        self.path, self.control = root / "control.sock", root / "input.ctl"
        console = Console(root / "display.fb", self.control, ("input", "click"))
        self.addCleanup(console.display.close)
        self.addCleanup(console.control.close)
        header = struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2)
        (root / "display.fb").write_bytes(header + bytes(range(8)))
        peer = patch("desktop_control.same_user", return_value=True)  # CI runs this on Linux; the check is Darwin's.
        peer.start()
        self.addCleanup(peer.stop)
        console.listen(self.path)
        self.child = Mock(poll=Mock(return_value=None), wait=Mock(return_value=0))
        thread = threading.Thread(target=console.serve_socket, args=(self.child,))
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(self.stop)

    def stop(self):
        self.child.poll.return_value = 0

    def client(self, *grants, path=None):
        args = ["-B", str(SERVER), "--socket", str(path or self.path)]
        for grant in grants:
            args += ["--allow", grant]
        return Client(StdioServerParameters(command=sys.executable, args=args), read_timeout_seconds=18)

    async def call(self, client, name, **args):
        reply = await client.call_tool("bridgevm_linux_" + name, args)
        self.assertEqual(reply.is_error, not reply.structured_content["ok"])
        return reply

    async def test_grants_select_the_tools(self):
        for grants, expected in (((), set()), (("click",), set()), (("frame-info",), {"frame_size"}), (("input",), {"key", "text"}),
                                 (("screen", "click"), {"screenshot", "click", "double_click", "drag"}),
                                 (("screen", "scroll", "resize", "power"), {"screenshot", "scroll", "resize", "request_power_button"})):
            async with self.client(*grants) as client:
                names = {tool.name.removeprefix("bridgevm_linux_") for tool in (await client.list_tools()).tools}
                self.assertEqual(names, {"status"} | expected)
        async with self.client() as client:
            self.assertFalse((await self.call(client, "key", key="enter")).structured_content["ok"])
        self.assertEqual(self.control.read_bytes(), b"")

    async def test_look_then_act(self):
        async with self.client("screen", "click", "input", "scroll") as client:
            status = (await self.call(client, "status", includePermissions=True)).structured_content
            self.assertEqual(status["launcherPermissions"], dict(input=True, click=True, resize=False, scroll=False))
            self.assertEqual(status["mcpPermissions"], dict(input=True, click=True, resize=False, scroll=True))
            shot = await self.call(client, "screenshot", crop=dict(x=1, y=0, width=1, height=1))
            self.assertEqual(shot.content[1].mime_type, "image/png")
            target = {key: shot.structured_content[key] for key in ("sessionId", "frameId")}
            self.assertTrue((await self.call(client, "click", **target, x=0, y=0)).structured_content["queued"])
            again = (await self.call(client, "click", **target, x=0, y=0)).structured_content
            self.assertEqual((again["error"], again["queued"]), ("stale-frame", False))
            text = await self.call(client, "text", sessionId=target["sessionId"], text="ls")
            self.assertEqual(text.structured_content["charactersQueued"], 2)
        self.assertEqual(self.control.read_bytes(), b"POINTER click:24576x16384\nKEY text-hex:6c73\n")

    async def test_a_lost_reply_is_unconfirmed_not_refused(self):
        async def hang_up(reader, writer):
            await reader.readline()
            writer.write(b'{"ok":true')
            writer.close()

        path = self.path.with_name("broken.sock")
        async with await asyncio.start_unix_server(hang_up, path=path):
            async with self.client("input", "power", path=path) as client:
                self.assertIsNone((await self.call(client, "key", sessionId="", key="tab")).structured_content["queued"])
                self.assertIsNone((await self.call(client, "request_power_button", sessionId="")).structured_content["requested"])
        async with self.client("input", path=self.path.with_name("missing.sock")) as client:
            self.assertIs((await self.call(client, "key", sessionId="", key="tab")).structured_content["queued"], False)


if __name__ == "__main__":
    unittest.main()
