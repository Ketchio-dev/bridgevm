"""Use the MCP SDK and a private Unix socket; no VM, firmware or guest media."""
import asyncio
import base64
from contextlib import ExitStack
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
import unittest

from mcp import Client
from mcp.client.stdio import StdioServerParameters

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from desktop_socket import SocketConsole
from desktop_stdio import KEY_TAPS


SERVER = Path(__file__).with_name("desktop_mcp.py")
STATUS = "bridgevm_linux_status"
SCREEN = "bridgevm_linux_screenshot"
POWER = "bridgevm_linux_request_power_button"
RESIZE = "bridgevm_linux_resize"
SCROLL = "bridgevm_linux_scroll"
TEXT = "bridgevm_linux_text"
CLICK = "bridgevm_linux_click"
DOUBLE = "bridgevm_linux_double_click"
DRAG = "bridgevm_linux_drag"


class Probe:
    def poll(self):
        return None


class DesktopMCP(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        files = ExitStack()
        self.addCleanup(files.close)
        root = Path(files.enter_context(tempfile.TemporaryDirectory(prefix="b.", dir="/tmp"))).resolve()
        self.path = root / "control.sock"
        self.control = root / "input.ctl"
        # Use the real launcher command implementation behind a replaceable test transport.
        self.console = SocketConsole(files, root / "display.fb", self.control)
        header = struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2)
        (root / "display.fb").write_bytes(header + bytes(range(8)))
        self.requests = []
        self.malformed = None
        server = await asyncio.start_unix_server(self.respond, sock=self.console.listener)
        self.addAsyncCleanup(server.wait_closed)
        self.addCleanup(server.close)

    async def respond(self, reader, writer):
        try:
            line = await reader.readline()
            if not line:
                return
            request = json.loads(line)
            self.requests.append(request.copy())
            reply = self.console.exchange(Probe(), request)
            data = json.dumps(dict(reply, sessionId=self.console.session)).encode() + b"\n"
            writer.write(data if self.malformed is None else self.malformed)
            await writer.drain()
        finally:
            writer.close()
            await writer.wait_closed()

    def client(self, *groups):
        args = ["-B", str(SERVER.resolve()), "--socket", str(self.path)]
        for group in groups:
            args.extend(["--allow", group])
        return Client(StdioServerParameters(command=sys.executable, args=args), read_timeout_seconds=18)

    async def call(self, client, name, *, error=False, **args):
        reply = await client.call_tool(name, args)
        self.assertEqual(reply.is_error, error)
        data = reply.structured_content
        self.assertEqual(json.loads(reply.content[0].text), data)
        self.assertNotIn(str(self.path.parent), str(data))
        self.assertNotIn("pngBase64", data)
        if name == SCREEN and not error:
            self.assertEqual(reply.content[1].mime_type, "image/png")
            self.assertTrue(base64.b64decode(reply.content[1].data, validate=True).startswith(b"\x89PNG"))
        else:
            self.assertEqual(len(reply.content), 1)
        return data

    async def test_read_only_and_independent_grants_across_reconnections(self):
        async with self.client() as client:
            self.assertEqual([t.name for t in (await client.list_tools()).tools], [STATUS])
            status = await self.call(client, STATUS)
            self.assertTrue(status["running"])
            await self.call(client, STATUS, path="/tmp", error=True)
            await self.call(client, SCREEN, error=True)
            await self.call(client, POWER, sessionId=status["sessionId"], error=True)
            self.assertEqual(self.requests, [{"command": "status"}])
        async with self.client("screen") as client:
            self.assertEqual(await self.call(client, STATUS), status)
            crop = dict(x=1, y=0, width=1, height=1)
            await self.call(client, SCREEN, crop=dict(crop, x=True), error=True)
            await self.call(client, SCREEN, path="/tmp", error=True)
            await self.call(client, POWER, sessionId=status["sessionId"], error=True)
            self.assertEqual(len(self.requests), 2)
            shot = await self.call(client, SCREEN, crop=crop)
            self.assertEqual(shot["metadata"]["cropX"], 1)
            self.assertEqual(shot["sessionId"], status["sessionId"])
        async with self.client("power") as client:
            self.assertNotIn(SCREEN, [t.name for t in (await client.list_tools()).tools])
            await self.call(client, POWER, sessionId="0" * 32, error=True)
            self.assertEqual(self.control.read_bytes(), b"")
            self.malformed = b'{"ok":true,"requested":true}'  # Lost end of the reply.
            unknown = await self.call(client, POWER, sessionId=status["sessionId"], error=True)
            self.assertIsNone(unknown["requested"])
            self.assertEqual(self.control.read_bytes(), b"POWERBUTTON\n")
            self.assertEqual(len(self.requests), 5, "Never replay an ambiguous write")

    async def test_frame_size_is_independent_and_preserves_the_latest_click_target(self):
        size = "bridgevm_linux_frame_size"
        click = "bridgevm_linux_click"
        meta = dict(scope="last-published-2d-frame", width=2, height=1)
        expected = dict(ok=True, sessionId=self.console.session, metadata=meta)
        async with self.client("frame-info") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(set(tools), {STATUS, size})
            self.assertTrue(tools[size].annotations.read_only_hint)
            self.assertEqual(tools[size].input_schema["properties"], {})
            await self.call(client, SCREEN, error=True)
            await self.call(client, size, error=True, sessionId=self.console.session)
            self.assertEqual(await self.call(client, size), expected)
            self.assertEqual(self.requests, [{"command": "frame-size"}])
            status = await self.call(client, STATUS, includePermissions=True)
            for field in ("launcherPermissions", "mcpPermissions"):
                self.assertEqual(status[field], dict(input=False, click=False, resize=False, scroll=False))
            for extra in (dict(frameId="0" * 32), dict(pngBase64="private"), dict(metadata=dict(meta, sequence=2)),
                          dict(metadata=dict(meta, scope="live")), dict(metadata=dict(meta, width=True)),
                          dict(metadata=dict(meta, height=0)), dict(metadata=dict(meta, width=16385))):
                self.malformed = json.dumps(dict(expected, **extra)).encode() + b"\n"
                failed = await self.call(client, size, error=True)
                self.assertEqual(set(failed), {"ok", "error"})
            # An older launcher refuses the unknown command. Say so, not just "invalid-request".
            old = dict(ok=False, error="invalid-request", sessionId=self.console.session)
            self.malformed = json.dumps(old).encode() + b"\n"
            self.assertIn("version", (await self.call(client, size, error=True))["error"])
            self.malformed = None
        self.assertEqual(self.control.read_bytes(), b"")
        self.console.allow_click = True
        async with self.client("screen", "click") as client:
            await self.call(client, size, error=True)
            shot = await self.call(client, SCREEN, crop=dict(x=1, y=0, width=1, height=1))
            async with self.client("frame-info") as observer:
                self.assertEqual(await self.call(observer, size), expected)
            args = dict(sessionId=shot["sessionId"], frameId=shot["frameId"], x=0, y=0)
            self.assertTrue((await self.call(client, click, **args))["queued"])
            await self.call(client, click, error=True, **args)
            self.assertEqual(self.control.read_bytes(), b"POINTER click:24576x16384\n")

    async def test_permission_status_is_explicit_read_only_and_separates_grants(self):
        self.console.allow_resize = self.console.allow_scroll = True
        plain = dict(ok=True, running=True, sessionId=self.console.session)
        launcher = dict(input=False, click=False, resize=True, scroll=True)
        query = dict(command="status", includePermissions=True)
        async with self.client("input", "resize", "click") as client:
            self.assertEqual(await self.call(client, STATUS), plain)
            discovered = await self.call(client, STATUS, includePermissions=True)
            local = dict(input=True, click=False, resize=False, scroll=False)
            self.assertEqual(discovered, dict(plain, launcherPermissions=launcher, mcpPermissions=local))
            self.assertEqual({t.name for t in (await client.list_tools()).tools}, {STATUS, "bridgevm_linux_key", TEXT})
            self.assertEqual(await self.call(client, STATUS, includePermissions=False), plain)
            self.assertEqual(self.console.exchange(Probe(), dict(query, includePermissions=False)), dict(ok=True, running=True))
            for value in (0, 1, "true"):
                await self.call(client, STATUS, includePermissions=value, error=True)
                self.assertFalse(self.console.exchange(Probe(), dict(query, includePermissions=value))["ok"])
            self.assertEqual(self.requests, [{"command": "status"}, query, {"command": "status"}])
        async with self.client("screen", "click", "scroll") as client:
            local = dict(input=False, click=True, resize=False, scroll=True)
            self.assertEqual((await self.call(client, STATUS, includePermissions=True))["mcpPermissions"], local)
            future = dict(plain, launcherPermissions=dict(launcher, futureGrant=True), private=str(self.path))
            self.malformed = json.dumps(future).encode() + b"\n"
            self.assertEqual(await self.call(client, STATUS, includePermissions=True),
                             dict(plain, launcherPermissions=launcher, mcpPermissions=local))
            for wire in (dict(ok=False, error="invalid-request", sessionId=self.console.session),
                         dict(plain, launcherPermissions=dict(launcher, input=1)), dict(plain, launcherPermissions={})):
                self.malformed = json.dumps(wire).encode() + b"\n"
                failed = await self.call(client, STATUS, includePermissions=True, error=True)
                self.assertIsNone(failed["launcherPermissions"])
                self.assertEqual(failed["mcpPermissions"], local)
                self.assertNotIn("running", failed)
                self.assertIn("unavailable", failed["error"])
            self.malformed = None
            self.assertEqual(await self.call(client, STATUS), plain)
            self.assertEqual(self.requests[3:], [query] * 5 + [{"command": "status"}])
            self.assertEqual(self.control.read_bytes(), b"")

    async def test_disabled_actions_do_not_spend_the_frame_but_validation_does(self):
        self.console.allow_click = True
        click = "bridgevm_linux_click"
        async with self.client("screen", "click", "input", "resize", "scroll") as client:
            shot = await self.call(client, SCREEN)
            ids = dict(sessionId=shot["sessionId"], frameId=shot["frameId"])
            await self.call(client, STATUS, includePermissions=True)
            for name, args in (("bridgevm_linux_key", dict(sessionId=ids["sessionId"], key="right")),
                               (RESIZE, dict(ids, mode="1440x900")), (SCROLL, dict(ids, x=0, y=0, direction="up"))):
                refused = await self.call(client, name, error=True, **args)
                self.assertEqual(refused, dict(ok=False, error="invalid-request", queued=False, sessionId=ids["sessionId"]))
            self.assertEqual(self.control.read_bytes(), b"")
            self.assertTrue((await self.call(client, click, **ids, x=0, y=0))["queued"])
            ids["frameId"] = (await self.call(client, SCREEN))["frameId"]
            await self.call(client, click, **ids, x=2, y=0, error=True)  # Reached frame validation.
            stale = await self.call(client, click, **ids, x=0, y=0, error=True)
            self.assertEqual(stale["error"], "stale-frame")
            self.assertEqual(self.control.read_bytes(), b"POINTER click:8192x16384\n")

    async def test_key_requires_launcher_and_tool_permission_and_current_session(self):
        key = "bridgevm_linux_key"
        args = dict(sessionId=self.console.session, key="right")
        async with self.client("screen", "power") as client:
            await self.call(client, key, error=True, **args)
            self.assertEqual(self.requests, [])
        async with self.client("input") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(set(tools), {STATUS, key, TEXT})
            self.assertTrue(tools[key].annotations.destructive_hint)
            names = tools[key].input_schema["properties"]["key"]["enum"]
            self.assertEqual(names, list(KEY_TAPS))  # The launcher accepts exactly what the tool offers.
            self.assertTrue({"backspace", "pagedown", "ctrl+c", "alt+tab"} <= set(names))
            await self.call(client, key, error=True, **args)  # launcher did not opt in
            self.console.allow_input = True
            await self.call(client, key, error=True, **dict(args, sessionId="0" * 32))
            for bad in (dict(args, key="right\nRESET"), dict(args, key="ctrl+alt+delete"), dict(args, repeat=2), dict(key="right")):
                await self.call(client, key, error=True, **bad)
            self.assertEqual(self.control.read_bytes(), b"")
            self.assertEqual(len(self.requests), 2)
            self.assertIs((await self.call(client, key, **args))["queued"], True)
            args["key"] = "ctrl+c"
            self.malformed = b'{"ok":true,"queued":true}'
            self.assertIsNone((await self.call(client, key, error=True, **args))["queued"])
            self.assertEqual(self.control.read_bytes(), b"KEY right\nKEY ctrl+c\n")
            self.assertEqual(len(self.requests), 4)

    async def test_text_reports_queued_characters_and_never_replays(self):
        args = dict(sessionId=self.console.session, text="ls -l ~/Notes_1.txt")
        async with self.client("screen", "power") as client:
            await self.call(client, TEXT, error=True, **args)
            self.assertEqual(self.requests, [])
        async with self.client("input") as client:
            tool = {t.name: t for t in (await client.list_tools()).tools}[TEXT]
            self.assertTrue(tool.annotations.destructive_hint)
            self.assertEqual(tool.input_schema["properties"]["text"]["maxLength"], 32)
            self.assertIn("US keyboard layout", tool.description)
            self.assertIn("until all the text appears before clicking or scrolling", tool.description)
            refused = await self.call(client, TEXT, error=True, **args)  # Launcher did not opt in.
            self.assertIs(refused["queued"], False)
            self.console.allow_input = True
            await self.call(client, TEXT, error=True, **dict(args, sessionId="0" * 32))
            for bad in ("", "a" * 33, "ls\n", "\t", "caf\u00e9", 7, None):
                await self.call(client, TEXT, error=True, **dict(args, text=bad))
            await self.call(client, TEXT, error=True, **dict(args, enter=True))
            self.assertEqual(self.control.read_bytes(), b"")
            self.assertEqual(len(self.requests), 2)
            sent = await self.call(client, TEXT, **args)
            self.assertEqual(sent, dict(ok=True, queued=True, charactersQueued=19, sessionId=self.console.session))
            line = b"KEY text-hex:" + args["text"].encode().hex().encode() + b"\n"
            self.assertEqual(self.control.read_bytes(), line)
            # A wrong or missing count is not a receipt for this text.
            for count in (18, True, None):
                self.malformed = json.dumps(dict(sent, charactersQueued=count)).encode() + b"\n"
                self.assertIsNone((await self.call(client, TEXT, error=True, **args))["queued"])
            self.assertEqual(self.control.read_bytes(), line * 4)
            self.assertEqual(len(self.requests), 6)

    async def test_one_click_uses_the_last_unchanged_crop_once(self):
        click = "bridgevm_linux_click"
        self.console.allow_click = True
        async with self.client("screen", "input") as client:
            self.assertNotIn(click, [t.name for t in (await client.list_tools()).tools])
            self.assertNotIn("frameId", await self.call(client, SCREEN))
        async with self.client("click") as client:
            self.assertEqual([t.name for t in (await client.list_tools()).tools], [STATUS])
        async with self.client("click", "screen") as client:
            self.assertEqual({t.name for t in (await client.list_tools()).tools}, {STATUS, SCREEN, click, DOUBLE, DRAG})
            self.console.allow_click = False
            self.assertNotIn("frameId", await self.call(client, SCREEN))
            self.console.allow_click = True
            async def target():
                shot = await self.call(client, SCREEN, crop=dict(x=1, y=0, width=1, height=1))
                return dict(x=0, y=0, sessionId=shot["sessionId"], frameId=shot["frameId"])
            old = await target()
            args = await target()
            for bad in (old, dict(args, sessionId="0"*32), dict(args, x=True), dict(args, x=1)):
                await self.call(client, click, error=True, **bad)
            args = await target()
            with (self.path.parent / "display.fb").open("r+b") as fb:
                fb.seek(24)
                fb.write(struct.pack("<Q", 4))
                fb.seek(68)
                fb.write(b"\xff")  # Visible pixel inside the crop changed.
            await self.call(client, click, error=True, **args)
            self.assertEqual(self.control.read_bytes(), b"")
            args = await target()
            self.assertTrue((await self.call(client, click, **args))["queued"])
            await self.call(client, click, error=True, **args)
            self.assertEqual(self.control.read_bytes(), b"POINTER click:24576x16384\n")
            args = await target()
            self.malformed = b'{"ok":true,"queued":true}'
            self.assertIsNone((await self.call(client, click, error=True, **args))["queued"])
            self.malformed = None
            await self.call(client, click, error=True, **args)
            self.assertEqual(self.control.read_bytes(), b"POINTER click:24576x16384\n" * 2)

    async def test_double_click_and_drag_follow_the_click_rules(self):
        async with self.client("screen", "scroll", "input") as client:
            self.assertFalse({DOUBLE, DRAG} & {t.name for t in (await client.list_tools()).tools})
        crop = dict(x=1, y=0, width=1, height=1)
        ends = {DOUBLE: dict(x=0, y=0), DRAG: dict(x=0, y=0, toX=1, toY=0)}
        lines = {DOUBLE: b"POINTER double-click:8192x16384\n", DRAG: b"POINTER drag:8192x16384:24576x16384\n"}
        async with self.client("screen", "click") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            written = b""
            for name, at in ends.items():
                self.assertTrue(tools[name].annotations.destructive_hint)
                for words in ("not proof of delivery", "new screenshot", "Never replay"):
                    self.assertIn(words, tools[name].description)

                async def target(**region):
                    shot = await self.call(client, SCREEN, **region)
                    return dict(at, sessionId=shot["sessionId"], frameId=shot["frameId"])

                self.console.allow_click = True
                args = await target()
                self.console.allow_click = False
                refused = await self.call(client, name, error=True, **args)
                self.assertEqual((refused["error"], refused["queued"]), ("invalid-request", False))
                self.console.allow_click = True
                sent = len(self.requests)
                for bad in (dict(x=True), dict(y=-1), dict(button="right"), dict(frameId=""), dict(toX="1")):
                    await self.call(client, name, error=True, **dict(args, **bad))
                self.assertEqual(len(self.requests), sent)
                await self.call(client, name, error=True, **dict(args, sessionId="0" * 32))
                self.assertTrue((await self.call(client, name, **args))["queued"])
                written += lines[name]
                self.assertEqual((await self.call(client, CLICK, error=True, x=0, y=0, sessionId=args["sessionId"],
                                                  frameId=args["frameId"]))["error"], "stale-frame")
                # The far end must be in the returned crop too, not only in the source.
                args = await target(crop=crop)
                outside = dict(args, **{"toX" if name == DRAG else "x": 1})
                self.assertEqual((await self.call(client, name, error=True, **outside))["error"], "invalid-request")
                args = await target()
                with (self.path.parent / "display.fb").open("r+b") as fb:
                    fb.seek(24)
                    sequence, = struct.unpack("<Q", fb.read(8))
                    fb.seek(24)
                    fb.write(struct.pack("<Q", sequence + 2))
                    fb.seek(68)
                    fb.write(bytes([sequence]))
                self.assertEqual((await self.call(client, name, error=True, **args))["error"], "stale-frame")
                args = await target()
                self.malformed = b'{"ok":true,"queued":true}'
                self.assertIsNone((await self.call(client, name, error=True, **args))["queued"])
                self.malformed = None
                written += lines[name]
                self.assertEqual((await self.call(client, name, error=True, **args))["error"], "stale-frame")
                self.assertEqual(self.control.read_bytes(), written)
            # Both ends of a drag count from the crop, not from the source.
            header = struct.pack("<6IQ32x", 0x42564642, 1, 4, 1, 16, 0x34325258, 90)
            (self.path.parent / "display.fb").write_bytes(header + bytes(range(16)))
            shot = await self.call(client, SCREEN, crop=dict(x=2, y=0, width=2, height=1))
            self.assertTrue((await self.call(client, DRAG, x=0, y=0, toX=1, toY=0, sessionId=shot["sessionId"],
                                             frameId=shot["frameId"]))["queued"])
            self.assertEqual(self.control.read_bytes(), written + b"POINTER drag:20480x16384:28672x16384\n")

    async def test_repaint_must_preserve_the_whole_returned_region(self):
        self.console.allow_click = self.console.allow_scroll = True
        display = self.path.parent / "display.fb"
        pixels = bytearray(18 * 18 * 4)

        def publish(sequence, width=18):
            header = struct.pack("<6IQ32x", 0x42564642, 1, width, 18, 72, 0x34325258, sequence)
            display.write_bytes(header + pixels)

        async with self.client("screen", "click", "scroll") as client:
            async def target():
                shot = await self.call(client, SCREEN, crop=dict(x=1, y=1, width=16, height=16))
                return dict(sessionId=shot["sessionId"], frameId=shot["frameId"], x=0, y=0)

            publish(2)
            old = await target()
            click = "bridgevm_linux_click"
            for index, (name, extra) in enumerate(((click, {}), (SCROLL, {"direction": "down"}))):
                args = dict(await target(), **extra)
                pixels[0] ^= 1  # Repaint outside the returned crop.
                pixels[4 * 19 + 3] ^= 1  # The unused X byte at the target isn't visible RGB.
                publish(4 + index * 4)
                await self.call(client, name, error=True, **dict(old, **extra))
                await self.call(client, name, error=True, **dict(args, frameId=""))
                self.assertTrue((await self.call(client, name, **args))["queued"])
                await self.call(client, name, error=True, **args)
                args = dict(await target(), **extra)
                pixels[4 * (16 * 18 + 16) + 2] ^= 1  # Far corner inside crop, not the target.
                publish(6 + index * 4)
                self.assertEqual((await self.call(client, name, error=True, **args))["error"], "stale-frame")

            args = await target()
            publish(11)  # Busy publication.
            self.assertIs((await self.call(client, click, error=True, **args))["queued"], False)
            publish(12)
            await self.call(client, click, error=True, **args)  # Even a failed validation spends the ID.
            args = await target()
            publish(14, width=17)  # Same crop still fits, but the pointer mapping changed.
            await self.call(client, click, error=True, **args)
            args = await target()
            original = display.rename(self.path.parent / "original")
            display.write_bytes(original.read_bytes())
            await self.call(client, SCROLL, error=True, **args, direction="up")
            original.replace(display)
            args = await target()
            publish(16, width=17)
            old_control = self.control.rename(self.path.parent / "old-control")
            self.control.touch()
            self.assertEqual((await self.call(client, click, error=True, **args))["error"], "control-unavailable")
            self.assertEqual(self.control.read_bytes(), b"")
            self.assertEqual(old_control.read_bytes(), b"POINTER click:2730x2730\nPOINTER scroll:-1@2730x2730\n")

    async def test_resize_requires_both_grants_and_a_single_use_frame(self):
        modes = ["1280x800", "1440x900", "1600x900", "1920x1080"]
        async with self.client("resize") as client:
            self.assertEqual([t.name for t in (await client.list_tools()).tools], [STATUS])
        async with self.client("screen", "resize") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(set(tools), {STATUS, SCREEN, RESIZE})
            self.assertEqual(tools[RESIZE].input_schema["properties"]["mode"]["enum"], modes)
            self.assertTrue(tools[RESIZE].annotations.destructive_hint)
            self.assertNotIn("frameId", await self.call(client, SCREEN))
            self.console.allow_resize = True
            shot = await self.call(client, SCREEN, crop=dict(x=1, y=0, width=1, height=1))
            args = dict(sessionId=shot["sessionId"], frameId=shot["frameId"], mode=modes[0])
            for bad in (dict(mode="1280x800@100"), dict(mode="800x600"), dict(mode="1280x800\nRESET"),
                        dict(mode=[modes[0]]), dict(width=42), dict(frameId="")):
                await self.call(client, RESIZE, error=True, **dict(args, **bad))
            self.assertEqual(len(self.requests), 2)
            await self.call(client, RESIZE, error=True, **dict(args, sessionId="0" * 32))
            # A new publication at the same source size is harmless for resize, even from a crop.
            with (self.path.parent / "display.fb").open("r+b") as fb:
                fb.seek(24)
                fb.write(struct.pack("<Q", 4))
            self.assertTrue((await self.call(client, RESIZE, **args))["queued"])
            self.assertEqual((await self.call(client, RESIZE, error=True, **args))["error"], "stale-frame")
            for mode in modes[1:]:
                shot = await self.call(client, SCREEN)
                args.update(frameId=shot["frameId"], mode=mode)
                if mode == modes[-1]:
                    self.malformed = b'{"ok":true,"queued":true}'
                    self.assertIsNone((await self.call(client, RESIZE, error=True, **args))["queued"])
                    self.malformed = None
                else:
                    self.assertTrue((await self.call(client, RESIZE, **args))["queued"])
            self.assertEqual(len([r for r in self.requests if r["command"] == "resize"]), 6)
            self.assertEqual(self.control.read_bytes(), b"RESIZE 1280x800\nRESIZE 1440x900\nRESIZE 1600x900\nRESIZE 1920x1080\n")

    async def test_scroll_is_one_signed_notch_at_the_latest_image_pixel(self):
        async with self.client("scroll") as client:
            self.assertEqual([t.name for t in (await client.list_tools()).tools], [STATUS])
        async with self.client("screen", "scroll") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(set(tools), {STATUS, SCREEN, SCROLL})
            self.assertEqual(tools[SCROLL].input_schema["properties"]["direction"]["enum"], ["up", "down"])
            self.assertTrue(tools[SCROLL].annotations.destructive_hint)
            self.assertNotIn("frameId", await self.call(client, SCREEN))
            self.console.allow_scroll = True

            async def target(**region):
                shot = await self.call(client, SCREEN, **region)
                return dict(sessionId=shot["sessionId"], frameId=shot["frameId"], x=0, y=0, direction="up")

            crop = dict(x=1, y=0, width=1, height=1)
            args = await target(crop=crop)
            for bad in (dict(direction="UP"), dict(direction="down\nRESET"), dict(direction=-1), dict(ticks=1),
                        dict(hold=True), dict(x=False), dict(y=0.0), dict(x=-1), dict(frameId="")):
                await self.call(client, SCROLL, error=True, **dict(args, **bad))
            self.assertEqual(len(self.requests), 2)
            await self.call(client, SCROLL, error=True, **dict(args, sessionId="0" * 32))
            await self.call(client, SCROLL, error=True, **dict(args, x=1))  # Outside crop, inside source.
            args = await target()
            with (self.path.parent / "display.fb").open("r+b") as fb:
                fb.seek(24)
                fb.write(struct.pack("<Q", 4))
                fb.seek(68)
                fb.write(b"\xff")  # Full frame: even a different pixel from the target matters.
            self.assertEqual((await self.call(client, SCROLL, error=True, **args))["error"], "stale-frame")
            self.assertEqual(self.control.read_bytes(), b"")
            args = await target(crop=crop)
            self.assertTrue((await self.call(client, SCROLL, **args))["queued"])
            await self.call(client, SCROLL, error=True, **args)
            args = dict(await target(), direction="down")
            self.malformed = b'{"ok":true,"queued":true}'
            before = len(self.requests)
            self.assertIsNone((await self.call(client, SCROLL, error=True, **args))["queued"])
            self.assertEqual(len(self.requests), before + 1)
            self.malformed = None
            await self.call(client, SCROLL, error=True, **args)
            self.assertEqual(self.control.read_bytes(), b"POINTER scroll:1@24576x16384\nPOINTER scroll:-1@8192x16384\n")

    async def test_replacement_is_not_enough_to_authorize_another_launch(self):
        async with self.client("power") as client:
            session = (await self.call(client, STATUS))["sessionId"]
            self.path.rename(self.path.with_name("old.sock"))
            replacement = await asyncio.start_unix_server(self.respond, path=self.path)
            async with replacement:
                os.chmod(self.path, 0o600)
                await self.call(client, POWER, sessionId=session, error=True)
                self.assertEqual(self.requests, [{"command": "status"}])
                self.assertEqual(self.control.read_bytes(), b"")


if __name__ == "__main__":
    unittest.main()
