"""Exercise a real MCP stdio connection and the actual vmctl guest client, without a VM."""
import asyncio
import base64
from contextlib import ExitStack
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unicodedata
import unittest
from unittest.mock import patch

from mcp import Client
from mcp.client.stdio import StdioServerParameters

import vmctl_fixture

SERVER = Path(__file__).resolve().parents[2] / "scripts/bridgevm_mcp.py"


class BridgeVMTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        temp = stack.enter_context(tempfile.TemporaryDirectory())
        self.fixture = stack.enter_context(vmctl_fixture.library(Path(temp)))
        self.vm = self.fixture.vm

    def client(self, *args):
        return Client(StdioServerParameters(command=sys.executable, args=[
            "-B", str(SERVER), "--bridgevm", str(self.fixture.bridgevm),
            "--library", str(self.fixture.library), "--timeout", "5", *args,
        ]), read_timeout_seconds=15)

    async def call(self, client, command, *, error=False, **args):
        response = await client.call_tool("bridgevm_" + command, args)
        self.assertEqual(response.is_error, error, response.content[0])
        self.assertEqual(response.structured_content, json.loads(response.content[0].text))
        self.assertEqual(response.structured_content["ok"], not error)
        return response.structured_content

    async def test_read_only_by_default_and_no_implicit_target(self):
        async with self.client() as client:
            tools = (await client.list_tools()).tools
            self.assertTrue(all(t.annotations.read_only_hint for t in tools))
            descriptions = {t.name: t.description for t in tools}
            self.assertIn("suspendStatePresent", descriptions["bridgevm_readiness"])
            self.assertIn("bridgevm_readiness", descriptions["bridgevm_status"])
            self.assertIn("suspending", descriptions["bridgevm_status"])
            self.assertIn("snapshot memory", descriptions["bridgevm_snapshot_list"])
            records = (await self.call(client, "list"))["records"]
            self.assertEqual([r["id"] for r in records], list(vmctl_fixture.IDS))
            self.assertNotIn("bundlePath", records[0])
            for command in ("start", "screenshot", "exec", "snapshot_create", "text", "caret"):
                await self.call(client, command, vm=self.vm, error=True)
            await self.call(client, "status", vm="--help", error=True)
            await self.call(client, "inspect", vm=self.vm, library="/tmp", error=True)
            self.assertEqual(len(self.fixture.calls), 1)
            ready = await self.call(client, "readiness", vm=self.vm)
            self.assertIs(ready["suspendStatePresent"], False)
            (self.fixture.library / self.vm / "state").write_text(json.dumps({"token": "fixture-run", "suspending": True}))
            status = await self.call(client, "status", vm=self.vm)
            self.assertIs(status["sessions"][0]["suspending"], True)
            saved = await self.call(client, "settings", vm=self.vm)
            self.assertEqual(saved["scope"], "saved-configuration")
            self.assertIs(saved["networkEnabled"], False)
            self.assertIs(saved["hardwareCursor"], True)
            self.assertIs(saved["sharedFolderConfigured"], True)
            self.assertNotIn("sharedFolderHostPath", saved)
            self.assertNotIn("sharedFolderGuestPath", saved)
            self.assertNotIn("microphoneEnabled", saved)
            self.assertNotIn("commandKeyMode", saved)  # No saved override.
            self.assertNotIn("configPath", saved)
            inventory = await self.call(client, "snapshot_list", vm=self.vm)
            self.assertEqual(inventory["snapshots"], [{"id": "20261212-120000.snapshot",
                                                        "live": False, "date": "2026-12-12T12:00:00Z"}])
        refused = await asyncio.to_thread(subprocess.run, [sys.executable, SERVER, "--allow", "input"],
                                          capture_output=True, timeout=10)
        self.assertEqual(refused.returncode, 2)
        self.assertIn(b"--vm", refused.stderr)

    def refusing_app(self):
        """Every command exits 1 with the report saved by the caller, as the native CLI does for a refusal."""
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
import json, sys
from pathlib import Path
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
print(Path(__file__).with_name('reply').read_text())
sys.exit(1)
''')
        return self.fixture.bridgevm.with_name("reply")

    async def test_refused_lifecycle_actions_pass_on_the_app_sentence_but_no_host_detail(self):
        reply = self.refusing_app()
        folder = str(self.fixture.library / self.vm)
        generic = "Check status and the BridgeVM app before trying again."
        gone = "This VM is not running in the app; check `bridgevm app status`."
        observed = "The app only observes this VM and cannot stop it; shut it down from the app's VM window."
        preparing = "BridgeVM is still preparing to start this VM. Wait until it starts, then try again."
        closing = "The previous Windows session is still closing its files. Try starting it again in a moment."
        unknown = f"No VM has the ID “{self.vm}” in this library. Run `bridgevm app list` to find its ID."
        launch = "BridgeVM couldn’t start the VM process, so quit and reopen BridgeVM and try again."
        no_3d = "Windows can’t be suspended with 3D graphics on. It is still running."
        only = "Only a running VM started by this app can be paused, resumed or suspended."
        cases = (  # command, native reason, error, unavailableReason
            ("start", closing, closing, None),
            ("start", unknown, unknown, None),
            # The only native sentence that carries a raw system error, on its second line.
            ("start", f"{launch}\nThe file “private.log” couldn’t be opened: {folder}", launch, None),
            ("start", f"Could not open {folder}", generic, None),
            ("start", r"Could not open C:\private file", generic, None),
            ("start", "ownerUnavailable", generic, "ownerUnavailable"),
            ("stop", observed, observed, None),
            ("stop", gone, gone, "notRunning"),
            ("stop", "deadlineExceeded", generic, "deadlineExceeded"),
            ("pause", preparing, preparing, "startPending"),
            ("resume", only, only, "notOwned"),
            ("suspend", no_3d, no_3d, None),
            ("suspend", None, generic, None),
        )
        async with self.client("--vm", self.vm, "--allow", "lifecycle", "--allow", "stop") as client:
            for command, reason, error, code in cases:
                with self.subTest(command=command, reason=reason):
                    kind, field = {"start": ("start.v2", "started"), "stop": ("stop.v2", "complete")}.get(
                        command, ("pause.v1", "requested"))
                    report = {"schema": f"bridgevm.app-{kind}", "vmID": self.vm, "libraryPath": folder, field: False,
                              "operation": command, "operationID": "private-operation", "unavailableReason": reason}
                    reply.write_text(json.dumps(report))
                    data = await self.call(client, command, vm=self.vm, error=True)
                    self.assertEqual(data["error"], error)
                    self.assertEqual(data.get("unavailableReason"), code)
                    self.assertNotIn("private", json.dumps(data))
                    self.assertNotIn(str(self.fixture.library), json.dumps(data))
        self.assertEqual(len(self.fixture.calls), len(cases))

    async def test_refused_settings_name_the_state_that_settings_cannot_show(self):
        reply = self.refusing_app()
        busy = "Shut down Windows, close Settings and wait for other VM operations to finish."
        suspended = ("Windows is suspended. Start it and shut it down, or choose Discard Suspended State in the VM’s menu, "
                     "then try again.")
        pending = "A change from the last run hasn’t been saved. Check this VM’s settings in BridgeVM."
        generic = "Read bridgevm_settings and check the VM in BridgeVM before trying again."
        cases = (
            ("network", dict(networkEnabled=True), "busy", busy),
            ("network", dict(networkEnabled=True), "suspended", suspended),
            ("retina", dict(retinaEnabled=True), "pendingSetting", pending),
            ("auto-start", dict(startWithBridgeVM=True), "busy", busy),
            ("auto-start", dict(startWithBridgeVM=True), "suspended",
             "Windows is suspended. Change automatic startup in BridgeVM Settings, or hold Option when opening BridgeVM to skip it once."),
            ("auto-start", dict(startWithBridgeVM=True), "pendingSetting",
             "An automatic startup change hasn’t been saved. Check this VM’s settings in BridgeVM."),
            ("network", dict(networkEnabled=True), "unconfirmed", generic),
            ("resources", dict(cpuCount=5, memoryMiB=4096), "hostResourceLimit", generic),
            ("network", dict(networkEnabled=True), "Private words", generic),
        )
        async with self.client("--vm", self.vm, "--allow", "network", "--allow", "retina", "--allow", "auto-start",
                               "--allow", "resources") as client:
            for group, args, reason, error in cases:
                with self.subTest(group=group, reason=reason):
                    reply.write_text(json.dumps(dict(args, schema=f"bridgevm.app-set-{group}.v1", scope="saved-configuration",
                                                     vmID=self.vm, complete=False, changed=False, unavailableReason=reason,
                                                     maximumCPUCount=4, memoryChoicesMiB=[2048, 4096])))
                    data = await self.call(client, "set_" + group.replace("-", "_"), vm=self.vm, error=True, **args)
                    self.assertEqual(data["error"], error)
                    self.assertEqual(data.get("unavailableReason"), None if " " in reason else reason)
                    self.assertEqual((data["changed"], data["maximumCPUCount"], data["memoryChoicesMiB"]), (False, 4, [2048, 4096]))

    async def test_disabled_groups_are_named_as_the_users_choice(self):
        async with self.client() as client:
            text = client.instructions
            for expected in ("lifecycle", "input", "exec", "--allow GROUP", "--vm ID", "Only the user", "restart"):
                self.assertIn(expected, text)
            for name in ("start", "pointer_pixel", "focus_window", "controls"):
                refused = await self.call(client, name, vm=self.vm, error=True)
                self.assertIn("disabled", refused["error"])
                self.assertIn("Only the user", refused["error"])
                self.assertNotIn("Unknown", refused["error"])
            unknown = await self.call(client, "format_disk", vm=self.vm, error=True)
            self.assertIn("Unknown tool", unknown["error"])
            self.assertNotIn("--allow", unknown["error"])
        async with self.client("--vm", self.vm, "--allow", "lifecycle") as client:
            disabled = client.instructions.partition("disabled: ")[2].partition(".")[0].split(", ")
            self.assertIn("stop", disabled)
            self.assertNotIn("lifecycle", disabled)
        self.assertEqual(self.fixture.calls, [])

    async def test_status_reports_runner_exits_without_exposing_process_identity(self):
        process, older = dict(token="private", processID=4242), dict(token="private older", processID=4242)
        exited = dict(process=process, reason="uncaughtSignal", status=15, logPath="private")
        stopped = dict(ownership="owned-exit-observed", connectionState="stopped", acceptedConfigurationDigest="private")
        owned = dict(ownership="owned", connectionState="connected", ownedProcess=process, standardAutomationPaths=False,
                     virtioGPUDevicePresent=True, audioOutputStartup="started", audioOutputReplacementFailed=True)
        sessions = [dict(stopped, lastOwnedExit=exited), dict(stopped, lastOwnedExit=exited, pendingStart=True),
                    dict(owned, lastOwnedExit=exited),  # The runner can exit before teardown finishes.
                    dict(owned, lastOwnedExit=dict(exited, process=older)), dict(owned)]
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\nprint({json.dumps(json.dumps(dict(savedConfiguration=dict(state='present', digest='private'), appInstanceID='private', sessions=sessions)))})")
        async with self.client() as client:
            data = await self.call(client, "status", vm=self.vm)
        rows = data["sessions"]
        outcome = dict(reason="uncaughtSignal", status=15)
        self.assertEqual([row.get("lastOwnedExit") for row in rows], [outcome, None, outcome, None, None])
        self.assertEqual(rows[4], {k: v for k, v in owned.items() if k != "ownedProcess"})
        self.assertNotIn("private", json.dumps(data))

    async def test_each_saved_setting_needs_its_own_grant_and_is_sent_once(self):
        # The native CLI echoes what it saved, here with a private field that must not leak.
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
import json, sys
from pathlib import Path
with Path(__file__).with_name("calls").open("a") as log:
    print(json.dumps(sys.argv[1:]), file=log)
print(Path(__file__).with_name("reply").read_text())
''')
        cases = (
            ("network", "set_network", dict(networkEnabled=False), ["--network", "off"], ("off", 0, None)),
            ("durability", "set_durable_disk_writes", dict(durableDiskWritesEnabled=True), ["--durable-disk-writes", "on"], ("on", 1)),
            ("auto-start", "set_auto_start", dict(startWithBridgeVM=False), ["--auto-start", "off"], ("off", 0)),
            ("hardware-cursor", "set_hardware_cursor", dict(hardwareCursorEnabled=True), ["--hardware-cursor", "on"], ("on", 1)),
            ("retina", "set_retina", dict(retinaEnabled=True), ["--retina", "on"], ("on", 1)),
            ("command-key", "set_command_key", dict(commandKeyMode="windows"), ["--command-key", "windows"], ("Mac", "win", True)),
            ("resolution", "set_resolution", dict(guestResolution="auto"), ["--resolution", "auto"], ("AUTO", "1280x720", "")),
            ("resources", "set_resources", dict(cpuCount=2, memoryMiB=4096), ["--cpus", "2", "--memory-mib", "4096"], (0, 65, 2.0)),
        )
        reply = self.fixture.bridgevm.with_name("reply")
        for group, tool, args, flags, invalid in cases:
            with self.subTest(group=group):
                others = [arg for case in cases if case[0] != group for arg in ("--allow", case[0])]
                async with self.client("--vm", self.vm, *others, "--allow", "input", "--allow", "lifecycle") as client:
                    refused = await self.call(client, tool, vm=self.vm, error=True, **args)
                    self.assertIn("disabled", refused["error"])
                async with self.client("--vm", self.vm, "--allow", group) as client:
                    tools = {t.name: t for t in (await client.list_tools()).tools}
                    self.assertEqual([n for n, t in tools.items() if not t.annotations.read_only_hint], ["bridgevm_" + tool])
                    self.assertTrue(tools["bridgevm_" + tool].annotations.destructive_hint)
                    field = next(iter(args))
                    for bad in invalid:
                        await self.call(client, tool, vm=self.vm, error=True, **dict(args, **{field: bad}))
                    await self.call(client, tool, vm=self.vm, error=True)
                    await self.call(client, tool, vm="other-vm", error=True, **args)
                    before = len(self.fixture.calls)
                    reply.write_text(json.dumps(dict(args, vmID=self.vm, complete=True, changed=False, savedDigest="private")))
                    saved = await self.call(client, tool, vm=self.vm, **args)
                    self.assertEqual(saved, dict(args, vmID=self.vm, complete=True, changed=False, ok=True, exitCode=0,
                                                 command=tool.replace("_", "-")))
                    self.assertEqual([call[3:-3] for call in self.fixture.calls[before:]], [flags])
        self.assertEqual(self.fixture.commands, [])

    async def test_keyboard_guidance_distinguishes_digits_shortcuts_and_holds(self):
        async with self.client("--vm", self.vm, "--allow", "input") as client:
            tools = {tool.name: tool.description for tool in (await client.list_tools()).tools}
            key = tools["bridgevm_key"]
            for example in ("bridgevm_text", 'text="7"', "ctrl+7", "down:", "up:"):
                self.assertIn(example, key)
            self.assertIn("confirmedCodepoints", tools["bridgevm_text"])
            await self.call(client, "key", vm=self.vm, key="down:ctrl", error=True)
            self.assertEqual(self.fixture.commands, [])
            await self.call(client, "key", vm=self.vm, key="ctrl+7")
            typed = await self.call(client, "text", vm=self.vm, text="7")
            self.assertEqual(typed["confirmedCodepoints"], 1)
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["KEYINPUT", "INPUTCAPS", "TEXTINPUT"])
            self.assertEqual([base64.b64decode(c.split()[2]) for c in self.fixture.commands[::2]], [b"ctrl+7", b"7"])

    async def test_input_info_queries_only_guest_tools(self):
        async with self.client("--vm", self.vm, "--allow", "input-info") as client:
            tools = (await client.list_tools()).tools
            self.assertTrue(all(tool.annotations.read_only_hint for tool in tools))
            await self.call(client, "key", vm=self.vm, key="enter", error=True)
            await self.call(client, "input_capabilities", vm="other-vm", error=True)
            self.assertEqual(self.fixture.calls, [])
            await self.call(client, "input_capabilities", vm=self.vm, error=True)  # Legacy fixture: no marker.

            def capabilities(command):
                request = command.split()[1]
                return command, (f"BVINPUT_CAPS {request} 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\n"
                                 f"| BVINPUT_POINTER {request} MIDDLE\n| private" + extension.format(request))

            with patch.object(vmctl_fixture, "reply", capabilities):
                for extension, advertised in (("", False), ("\n| BVINPUT_POINTER other DOUBLECLICK", False),
                                              ("\n| BVINPUT_POINTER {} DOUBLECLICK", True)):
                    result = await self.call(client, "input_capabilities", vm=self.vm)
                    self.assertIs(result["inputCapabilities"]["flags"]["doubleClick"], advertised)
            self.assertTrue(result["inputCapabilities"]["flags"]["middleButton"])
            self.assertFalse(result["inputCapabilities"]["flags"]["keyHold"])
            self.assertNotIn("private", json.dumps(result))
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["INPUTCAPS"] * 4)

    async def test_caret_is_separate_from_input_info_screen_and_input(self):
        async with self.client("--vm", self.vm, "--allow", "input-info", "--allow", "screen", "--allow", "input") as client:
            await self.call(client, "caret", vm=self.vm, error=True)
        async with self.client("--vm", self.vm, "--allow", "caret") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertTrue(tools["bridgevm_caret"].annotations.read_only_hint)
            for command in ("input_capabilities", "key", "text", "pointer", "pointer_pixel", "screenshot", "exec"):
                self.assertNotIn("bridgevm_" + command, tools)
            await self.call(client, "caret", vm="other-vm", error=True)
            await self.call(client, "caret", vm=self.vm, x=10, error=True)
            self.assertEqual(self.fixture.calls, [])

            def reply(command):
                return command, answer

            with patch.object(vmctl_fixture, "reply", reply):
                answer = "BVCARET 32 87 0 14"
                result = await self.call(client, "caret", vm=self.vm)
                self.assertEqual(result["caret"], dict(x=32, y=87, width=0, height=14))
                self.assertNotIn("private", str(result))
                answer = "BVCARET none"
                self.assertIsNone((await self.call(client, "caret", vm=self.vm))["caret"])
                answer = "BVCARET none\n| BVCARET private"
                refused = await self.call(client, "caret", vm=self.vm, error=True)
                self.assertNotIn("private", str(refused))
                self.assertNotIn("caret", refused)
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["CARET"] * 3)
            self.assertEqual(len({c.split()[1] for c in self.fixture.commands}), 3)

    async def test_guest_desktop_permissions_and_launch_receipt(self):
        async with self.client("--vm", self.vm, "--allow", "apps") as client:
            await self.call(client, "windows", vm=self.vm, error=True)
            await self.call(client, "launch_app", vm=self.vm, appId=vmctl_fixture.APP_ID, error=True)
            await self.call(client, "apps", vm="other-vm", error=True)
            self.assertEqual(self.fixture.calls, [])
            apps = (await self.call(client, "apps", vm=self.vm))["apps"]
            self.assertEqual(apps, [{"id": vmctl_fixture.APP_ID, "name": vmctl_fixture.APP_NAME}])
        async with self.client("--vm", self.vm, "--allow", "launch", "--allow", "windows") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            launch = tools["bridgevm_launch_app"].description
            self.assertIn("apps[].id", launch)
            self.assertIn("bridgevm_windows", launch)
            refused = await self.call(client, "launch_app", vm=self.vm, appId="not-listed", error=True)
            self.assertIs(refused["requested"], False)
            launched = await self.call(client, "launch_app", vm=self.vm, appId=apps[0]["id"])
            self.assertIs(launched["requested"], True)
            windows = (await self.call(client, "windows", vm=self.vm))["windows"]
            self.assertEqual(windows[0]["title"], "문서 🙂")
            self.assertTrue(windows[0]["foreground"])
            self.assertFalse(windows[0]["minimized"])
        self.assertEqual(sum(c.startswith("STARTAPP ") for c in self.fixture.commands), 1)

    async def test_files_move_only_through_the_users_folder_with_one_permission_per_direction(self):
        folder = self.fixture.library.parent / "transfer"
        folder.mkdir()
        (folder / "notes.txt").write_text("from the Mac")
        (self.fixture.library.parent / "secret.txt").write_text("secret")
        (folder / "link.txt").symlink_to(self.fixture.library.parent / "secret.txt")
        put, get = dict(vm=self.vm, name="notes.txt"), dict(vm=self.vm, guestPath=vmctl_fixture.GUEST_FILE)
        async with self.client("--vm", self.vm, "--files", str(folder), "--allow", "get-file") as client:
            await self.call(client, "put_file", error=True, **put)
            for path in (r"C:\out", r"C:\out\.zshrc", r"C:\out\..", r"C:\out\a/b", "result.txt", "/home/me/", "/home/me/.ssh"):
                await self.call(client, "get_file", vm=self.vm, guestPath=path, error=True)
            data = await self.call(client, "get_file", **get)
            self.assertEqual(data["file"], dict(name="result.txt", bytes=12))
            self.assertNotIn(str(folder), json.dumps(data))
            self.assertEqual((folder / "result.txt").read_text(), "from Windows")
            again = await self.call(client, "get_file", error=True, vm=self.vm, windowsPath=vmctl_fixture.GUEST_FILE)
            self.assertIn("already exists", again["error"])
        async with self.client("--vm", self.vm, "--files", str(folder), "--allow", "put-file") as client:
            await self.call(client, "get_file", error=True, **get)
            for name in ("../secret.txt", "link.txt", "missing.txt", ".hidden"):
                await self.call(client, "put_file", vm=self.vm, name=name, error=True)
            data = await self.call(client, "put_file", **put)
            self.assertEqual(data["file"], dict(folder="Desktop", name="notes.txt", bytes=12))
        self.assertEqual(self.fixture.received, {"notes.txt": b"from the Mac"})
        (self.fixture.library / self.vm / "linux").touch()
        (folder / "result.txt").unlink()
        async with self.client("--vm", self.vm, "--files", str(folder), "--allow", "get-file") as client:
            await self.call(client, "get_file", vm=self.vm, guestPath=vmctl_fixture.LINUX_FILE)
        self.assertEqual((folder / "result.txt").read_text(), "from Linux")
        refused = await asyncio.to_thread(subprocess.run, [sys.executable, SERVER, "--vm", "x", "--allow", "put-file"],
                                          capture_output=True, timeout=10)
        self.assertIn(b"--files", refused.stderr)

    async def test_windows_can_wait_for_a_title(self):
        async with self.client("--vm", self.vm, "--allow", "windows") as client:
            await self.call(client, "windows", vm=self.vm, waitForTitle="문서")
            closed = await self.call(client, "windows", vm=self.vm, error=True, waitForClosed=dict(hwnd="123", pid=456))
            self.assertIn("still open", closed["error"])
            self.assertEqual(closed["windows"][0]["title"], "문서 🙂")
            await self.call(client, "windows", vm=self.vm, error=True, waitForTitle="문서", waitForClosed=dict(hwnd="123", pid=456))

    async def test_custom_launch_paths_block_stale_captures_and_input_but_not_status(self):
        folder = self.fixture.library / self.vm
        state = folder / "state"
        original = json.loads(state.read_text())
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input") as client:
            # A previous run's valid-looking display.fb still exists at the standard path.
            state.write_text(json.dumps(dict(original, standardAutomationPaths=False)))
            await self.call(client, "screenshot", vm=self.vm, error=True)
            await self.call(client, "key", vm=self.vm, key="enter", error=True)
            self.assertEqual((folder / "metadata/hvf.ctl").read_bytes(), b"")
            await self.call(client, "wait_guest", vm=self.vm)
            row, = (await self.call(client, "status", vm=self.vm))["sessions"]
            self.assertIs(row["standardAutomationPaths"], False)
            self.assertEqual(row["configurationMatch"], "same")
            state.write_text(json.dumps(dict(original, standardAutomationPaths=True)))
            await self.call(client, "screenshot", vm=self.vm)
            state.write_text(json.dumps(original))  # Legacy owner: status unknown, existing commands unchanged.
            self.assertNotIn("standardAutomationPaths", (await self.call(client, "status", vm=self.vm))["sessions"][0])
            await self.call(client, "screenshot", vm=self.vm)

    async def test_focus_without_input_preserves_read_only_captures(self):
        async with self.client("--vm", self.vm, "--allow", "windows", "--allow", "focus", "--allow", "screen") as client:
            focused = await self.call(client, "focus_window", vm=self.vm, hwnd="123", pid=456)
            self.assertIs(focused["foreground"], True)
            meta = (await self.call(client, "screenshot", vm=self.vm))["metadata"]
            self.assertIn("changeId", meta)
            self.assertNotIn("frameId", meta)

    async def test_frame_size_is_opt_in_and_returns_only_published_dimensions(self):
        async with self.client("--vm", self.vm) as client:
            default = {t.name for t in (await client.list_tools()).tools}
            self.assertNotIn("bridgevm_frame_size", default)
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input") as client:
            self.assertNotIn("bridgevm_frame_size", {t.name for t in (await client.list_tools()).tools})
            await self.call(client, "frame_size", vm=self.vm, error=True)

        grant = ("--vm", self.vm, "--allow", "frame-info")
        meta = dict(scope="last-published-2d-frame", width=2, height=1)
        expected = dict(schema="bridgevm.vmctl.v1", command="frame-size", vm=self.vm, ok=True, exitCode=0, metadata=meta)
        async with self.client(*grant) as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(set(tools), default | {"bridgevm_frame_size"})
            tool = tools["bridgevm_frame_size"]
            self.assertTrue(tool.annotations.read_only_hint)
            self.assertEqual(set(tool.input_schema["properties"]), {"vm"})
            await self.call(client, "frame_size", vm="other-vm", error=True)
            await self.call(client, "frame_size", vm=self.vm, waitForChangeSince="a" * 32, error=True)
            state = self.fixture.library / self.vm / "state"
            original = json.loads(state.read_text())
            state.write_text(json.dumps(dict(original, standardAutomationPaths=False)))
            await self.call(client, "frame_size", vm=self.vm, error=True)
            state.write_text(json.dumps(original))
            response = await client.call_tool("bridgevm_frame_size", {"vm": self.vm})
            self.assertEqual(len(response.content), 1)
            self.assertEqual(json.loads(response.content[0].text), expected)
            self.assertEqual(response.structured_content, expected)
            self.assertEqual(self.fixture.commands, [])
            display = self.fixture.library / self.vm / "logs/hvf/display.fb"
            pixels = display.read_bytes()
            display.unlink()
            failed = await self.call(client, "frame_size", vm=self.vm, error=True)
            self.assertNotIn("metadata", failed)
            self.assertNotIn(str(display.parent), str(failed))
            display.write_bytes(pixels)

        async with self.client(*grant, "--allow", "screen", "--allow", "input") as client:
            first = (await self.call(client, "screenshot", vm=self.vm))["metadata"]
            self.assertEqual(await self.call(client, "frame_size", vm=self.vm), expected)
            await self.call(client, "pointer_pixel", vm=self.vm, frameId=first["frameId"], action="click", x=0, y=0)
            display = self.fixture.library / self.vm / "logs/hvf/display.fb"
            pixels = bytearray(display.read_bytes())
            pixels[24], pixels[-4] = 4, 0
            display.write_bytes(pixels)
            changed = await self.call(client, "screenshot", vm=self.vm, waitForChangeSince=first["changeId"])
            self.assertIs(changed["changed"], True)

    async def test_screen_only_wait_checks_visible_crop_and_never_grants_input(self):
        async with self.client("--vm", self.vm, "--allow", "screen") as client:
            initial = await self.call(client, "screenshot", vm=self.vm, crop=dict(x=1, y=0, width=1, height=1))
            meta = initial["metadata"]
            self.assertNotIn("frameId", meta)
            self.assertNotIn("changeRef", meta)
            self.assertNotIn("runRef", meta)
            args = dict(vm=self.vm, waitForChangeSince=meta["changeId"])
            await self.call(client, "screenshot", error=True, crop=dict(x=0, y=0, width=1, height=1), **args)
            display = self.fixture.library / self.vm / "logs/hvf/display.fb"
            pixels = bytearray(display.read_bytes())
            pixels[24], pixels[-4] = 4, 0
            display.write_bytes(pixels)  # An app may already have painted before the wait starts.
            changed = (await self.call(client, "screenshot", **args))["metadata"]
            self.assertEqual((changed["width"], changed["cropX"], changed["sequence"]), (1, 1, 4))
            self.assertNotEqual(changed["changeId"], meta["changeId"])
            self.assertNotIn("frameId", changed)
            await self.call(client, "screenshot", error=True, **args)
            self.assertEqual(self.fixture.commands, [])

    async def test_changed_image_does_not_grant_or_preserve_pixel_input(self):
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input") as client:
            first = (await self.call(client, "screenshot", vm=self.vm))["metadata"]
            display = self.fixture.library / self.vm / "logs/hvf/display.fb"
            pixels = bytearray(display.read_bytes())
            pixels[24], pixels[-4] = 4, 0
            display.write_bytes(pixels)
            changed = await self.call(client, "screenshot", vm=self.vm, waitForChangeSince=first["changeId"])
            self.assertIs(changed["changed"], True)
            self.assertNotIn("frameId", changed["metadata"])
            for key in (first["frameId"], changed["metadata"]["changeId"]):
                await self.call(client, "pointer_pixel", vm=self.vm, frameId=key, action="click", x=0, y=0, error=True)
            self.assertEqual(self.fixture.commands, [])

    async def test_controls_requires_windows_and_uses_only_the_read_only_guest_lane(self):
        target = dict(vm=self.vm, hwnd="123", pid=456)
        for group in ("controls", "windows"):
            async with self.client("--vm", self.vm, "--allow", group) as client:
                self.assertNotIn("bridgevm_controls", [t.name for t in (await client.list_tools()).tools])
                await self.call(client, "controls", error=True, **target)
        async with self.client("--vm", self.vm, "--allow", "controls", "--allow", "windows") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertTrue(tools["bridgevm_controls"].annotations.read_only_hint)
            self.assertFalse({"bridgevm_exec", "bridgevm_pointer", "bridgevm_focus_window", "bridgevm_screenshot"} & tools.keys())
            for bad in (dict(vm="other-vm"), dict(hwnd="0"), dict(pid=True), dict(action="click")):
                await self.call(client, "controls", error=True, **dict(target, **bad))
            self.assertEqual(self.fixture.calls, [])
            self.fixture.window = "123 456 20 10 800 600"
            self.hold_inspect()
            root = self.fixture.bridgevm.parent
            pending = asyncio.create_task(self.call(client, "controls", **target))
            try:
                async with asyncio.timeout(5):
                    while not (root / "held").exists():
                        await asyncio.sleep(.02)
                await self.call(client, "windows", vm=self.vm, error=True)
                await self.call(client, "status", vm=self.vm)
                self.assertEqual(self.fixture.commands, [])
            finally:
                (root / "release").touch()
                data = await pending
            self.assertEqual(data["controls"][0]["automationId"], "num7Button")
            self.assertNotIn("value", data["controls"][1])  # A password field.
            self.assertNotIn("title", json.dumps(data))
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["PING"])
            with patch.object(vmctl_fixture, "reply", lambda c: (c, "private diagnostic")):
                failed = await self.call(client, "controls", error=True, **target)
            self.assertNotIn("private", json.dumps(failed))
            self.assertNotIn("controls", failed)

    async def test_press_control_has_its_own_permission_and_is_never_repeated(self):
        press = dict(vm=self.vm, hwnd="123", pid=456, type="button", name="칠 🙂")
        async with self.client("--vm", self.vm, "--allow", "controls", "--allow", "windows", "--allow", "input") as client:
            await self.call(client, "press_control", error=True, **press)
        async with self.client("--vm", self.vm, "--allow", "controls", "--allow", "windows", "--allow", "press-control",
                               "--allow", "screen", "--allow", "input") as client:
            tool, = [t for t in (await client.list_tools()).tools if t.name == "bridgevm_press_control"]
            self.assertTrue(tool.annotations.destructive_hint)
            for bad in (dict(vm="other-vm"), dict(type="button x"), dict(automationId=""), dict(times=2)):
                await self.call(client, "press_control", error=True, **dict(press, **bad))
            self.assertEqual(self.fixture.commands, [])
            frame = (await self.call(client, "screenshot", vm=self.vm))["metadata"]["frameId"]
            self.assertIs((await self.call(client, "press_control", automationId="num7Button", **press))["requested"], True)
            stale = await self.call(client, "pointer_pixel", vm=self.vm, frameId=frame, action="click", x=0, y=0, error=True)
            self.assertIn("new screenshot", stale["error"])  # The press may have changed what is there.
            self.assertIs((await self.call(client, "press_control", error=True, **dict(press, name="--help")))["requested"], False)
            with patch.object(vmctl_fixture, "reply", lambda c: (c, "SENT invoke")):
                self.assertIsNone((await self.call(client, "press_control", error=True, **press))["requested"])
            self.assertEqual(len(self.fixture.commands), 3)

    async def test_set_field_needs_input_and_can_return_the_state_afterwards(self):
        field = dict(vm=self.vm, hwnd="123", pid=456, type="edit", name="이름")
        grants = ("--vm", self.vm, "--allow", "controls", "--allow", "windows")
        async with self.client(*grants, "--allow", "press-control") as client:
            await self.call(client, "set_field", error=True, text="x", **field)
            data = await self.call(client, "windows", vm=self.vm, returnState=True)
            self.assertEqual((len(data["windows"]), len(data["controls"])), (1, 3))
        self.fixture.commands.clear()
        async with self.client(*grants, "--allow", "input") as client:
            await self.call(client, "set_field", error=True, text="x", **dict(field, type="button"))
            data = await self.call(client, "set_field", text="--값", returnState=True, **field)
            self.assertEqual((data["requested"], len(data["controls"])), (True, 3))
        self.assertEqual(base64.b64decode(self.fixture.commands[0].split()[-1]).decode(), "--값")
        self.assertEqual(len(self.fixture.commands), 3)

    async def test_a_linux_vm_uses_the_same_input_and_screen_tools(self):
        (self.fixture.library / self.vm / "linux").touch()
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input", "--allow", "windows") as client:
            self.assertEqual((await self.call(client, "list"))["records"][0]["guestOS"], "linux")
            frame = (await self.call(client, "screenshot", vm=self.vm))["metadata"]
            await self.call(client, "pointer_pixel", vm=self.vm, frameId=frame["frameId"], action="click", x=1, y=0)
            await self.call(client, "text", vm=self.vm, text="ls\n")
            self.assertIn("Guest Tools", (await self.call(client, "windows", vm=self.vm, error=True))["error"])
        self.assertEqual(self.fixture.live, ["POINTER click:24576x16384", "KEY text-hex:6c73", "KEY enter"])

    async def test_focus_requires_both_permissions_and_a_fresh_foreground_observation(self):
        target = dict(vm=self.vm, hwnd="123", pid=456)
        for group in ("windows", "focus"):
            async with self.client("--vm", self.vm, "--allow", group) as client:
                self.assertNotIn("bridgevm_focus_window", [t.name for t in (await client.list_tools()).tools])
        async with self.client("--vm", self.vm, "--allow", "windows", "--allow", "focus",
                               "--allow", "screen", "--allow", "input") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertTrue(tools["bridgevm_focus_window"].annotations.destructive_hint)
            await self.call(client, "focus_window", error=True, **dict(target, pid=457))
            same = await self.call(client, "focus_window", **target)
            self.assertIs(same["requested"], False)
            self.assertTrue(same["foreground"])
            frame = (await self.call(client, "screenshot", vm=self.vm))["metadata"]
            self.fixture.window_flags = "min=1"
            switched = await self.call(client, "focus_window", **target)
            stale = await self.call(client, "pointer_pixel", vm=self.vm, frameId=frame["frameId"],
                                    action="click", x=0, y=0, error=True)
            self.assertIn("new screenshot", stale["error"])
            self.assertTrue(switched["requested"] and switched["foreground"])
            self.assertNotIn("title", switched)
            self.fixture.window_flags = ""
            self.fixture.focus_outcome = "unchanged"
            await self.call(client, "focus_window", error=True, **target)
            self.fixture.focus_outcome = "refused"
            denied = await self.call(client, "focus_window", error=True, **target)
            self.assertIs(denied["requested"], False)
            self.assertIn("update Guest Tools", denied["error"])
            self.fixture.focus_outcome = "restart"
            unknown = await self.call(client, "focus_window", error=True, **target)
            self.assertIsNone(unknown["requested"])
            requests = [c for c in self.fixture.commands if not c.startswith("WINLIST ")]
            self.assertEqual(len(requests), 5)
            for command in requests:
                self.assertRegex(command, r"^WINRESTORE focus:123:45[67]:[a-f0-9-]{36}$")

    async def test_window_crop_checks_the_foreground_before_capture_and_pixel_input(self):
        target = dict(hwnd="123", pid=456)
        async with self.client("--vm", self.vm, "--allow", "screen") as client:
            await self.call(client, "screenshot", vm=self.vm, window=target, error=True)
            self.assertEqual(self.fixture.calls, [])
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "windows", "--allow", "input") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertNotIn("bridgevm_exec", tools)
            window = tools["bridgevm_screenshot"].description
            for field in ("sole foreground", "minimized", "popup", "taskbar"):
                self.assertIn(field, window)
            pixel = tools["bridgevm_pointer_pixel"].description
            for hint in ("metadata.frameId", "zero-based", "top left", "do not add cropX or cropY"):
                self.assertIn(hint, pixel)
            self.fixture.window = "123 456 1 0 1 1"
            await self.call(client, "screenshot", vm=self.vm, window=target, crop=dict(x=0, y=0, width=1, height=1), error=True)
            self.assertEqual(self.fixture.commands, [])
            capture = await self.call(client, "screenshot", vm=self.vm, window=target)
            meta = capture["metadata"]
            self.assertEqual((meta["window"], meta["cropX"], meta["width"]), (target, 1, 1))
            self.assertNotIn("title", meta["window"])
            click = dict(vm=self.vm, frameId=meta["frameId"], action="click", x=0, y=0)
            await self.call(client, "pointer_pixel", **click)
            self.assertEqual(base64.b64decode(self.fixture.commands[-1].split()[2]), b"click:2x1/24576x16384@123:456:1,0,1,1")
            self.fixture.window = "123 456 0 0 1 1"  # The same window moved.
            denied = await self.call(client, "pointer_pixel", error=True, **click)
            self.assertIn("window", denied["error"])
            self.assertEqual(sum(c.startswith("POINTERINPUT ") for c in self.fixture.commands), 2)
            self.assertIn("new screenshot", (await self.call(client, "pointer_pixel", error=True, **click))["error"])

    async def test_button_center_is_relative_to_the_captured_window(self):
        self.fixture.window = "123 456 20 10 800 600"
        display = self.fixture.library / self.vm / "logs/hvf/display.fb"
        header = struct.pack("<6IQ32x", 0x42564642, 1, 1024, 768, 4096, 0x34325258, 4)
        display.write_bytes(header + bytes(4096 * 768))
        async with self.client("--vm", self.vm, "--allow", "windows", "--allow", "controls",
                               "--allow", "screen", "--allow", "input") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertNotIn("bridgevm_exec", tools)
            target = dict(hwnd="123", pid=456)
            info = await self.call(client, "controls", vm=self.vm, **target)
            button, = [b for b in info["controls"] if b.get("automationId") == "num7Button"]
            meta = (await self.call(client, "screenshot", vm=self.vm, window=target))["metadata"]
            x = button["x"] + button["width"] // 2 - meta["cropX"]
            y = button["y"] + button["height"] // 2 - meta["cropY"]
            self.assertEqual((x, y), (30, 20))
            await self.call(client, "pointer_pixel", vm=self.vm, frameId=meta["frameId"], action="click", x=x, y=y)
            self.assertEqual(base64.b64decode(self.fixture.commands[-1].split()[2]),
                             b"click:1024x768/1616x1301@123:456:20,10,800,600")
            self.assertIn("subtract its cropX and cropY", tools["bridgevm_controls"].description)

    async def test_doubleclick_is_one_batch_and_keeps_the_window_hit_guard(self):
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "windows", "--allow", "input") as client:
            point = dict(vm=self.vm, action="doubleclick", x=0, y=0)
            inserted = await self.call(client, "pointer", **point)
            self.assertEqual(inserted["insertedEvents"], 2)
            self.fixture.window = "123 456 1 0 1 1"
            shot = await self.call(client, "screenshot", vm=self.vm, window=dict(hwnd="123", pid=456))
            point["frameId"] = shot["metadata"]["frameId"]
            inserted = await self.call(client, "pointer_pixel", **point)
            self.assertEqual(inserted["insertedEvents"], 2)
            guarded = b"doubleclick:2x1/24576x16384@123:456:1,0,1,1"
            self.assertEqual([base64.b64decode(c.split()[2]) for c in self.fixture.commands if c.startswith("POINTERINPUT ")],
                             [b"doubleclick:0x0", guarded])

    async def test_drag_uses_two_pixels_of_the_latest_image_once(self):
        tool = "drag_pixel"
        for group in ("screen", "input"):
            async with self.client("--vm", self.vm, "--allow", group) as client:
                self.assertNotIn("bridgevm_" + tool, [t.name for t in (await client.list_tools()).tools])
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "windows", "--allow", "input") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertTrue(tools["bridgevm_drag_pixel"].annotations.destructive_hint)
            self.assertFalse(tools["bridgevm_drag_pixel"].annotations.read_only_hint)

            async def target(**region):
                shot = await self.call(client, "screenshot", vm=self.vm, **region)
                return dict(vm=self.vm, frameId=shot["metadata"]["frameId"], x=0, y=0, toX=1, toY=0)

            sent = lambda: [base64.b64decode(c.split()[2]) for c in self.fixture.commands if c.startswith("POINTERINPUT ")]
            drag = await target()
            for bad in (dict(toX=2), dict(toY=1), dict(x=2), dict(toX=0), dict(toX=1.0), dict(frameId="0" * 32), dict(action="click")):
                await self.call(client, tool, error=True, **dict(drag, **bad))
            self.assertEqual(self.fixture.commands, [])
            self.assertEqual((await self.call(client, tool, **drag))["insertedEvents"], 2)
            self.assertEqual(sent(), [b"drag:2x1/8192x16384,24576x16384"])
            # What was under both pixels may have moved, so even a confirmed drag spends the image.
            await self.call(client, tool, error=True, **drag)
            await self.call(client, "pointer_pixel", error=True, vm=self.vm, frameId=drag["frameId"], action="click", x=0, y=0)
            display = self.fixture.library / self.vm / "logs/hvf/display.fb"
            display.write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 4, 1, 16, 0x34325258, 4) + bytes(16))
            self.fixture.window = "123 456 1 0 3 1"
            drag = await target(window=dict(hwnd="123", pid=456))
            await self.call(client, tool, **dict(drag, x=1, toX=2))
            self.assertEqual(sent()[-1], b"drag:4x1/20480x16384,28672x16384@123:456:1,0,3,1")
            drag = await target()
            with patch.object(vmctl_fixture, "reply", lambda command: (" ".join(command.split()[:2]), "no receipt")):
                uncertain = await self.call(client, tool, error=True, **drag)
            self.assertIn("not replayed", uncertain["error"])
            await self.call(client, tool, error=True, **drag)
            self.assertEqual(len(sent()), 3)

    async def test_pixel_input_is_relative_to_latest_image_and_bound_to_its_run(self):
        for group in ("screen", "input"):
            async with self.client("--vm", self.vm, "--allow", group) as client:
                self.assertNotIn("bridgevm_pointer_pixel", [t.name for t in (await client.list_tools()).tools])
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input") as client:
            first = await self.call(client, "screenshot", vm=self.vm)
            tile = await self.call(client, "screenshot", vm=self.vm, crop=dict(x=1, y=0, width=1, height=1))
            self.assertNotIn("runRef", tile["metadata"])
            self.assertNotIn("fixture-run", json.dumps(tile))
            click = dict(vm=self.vm, frameId=tile["metadata"]["frameId"], action="click", x=0, y=0)
            await self.call(client, "pointer_pixel", error=True, **dict(click, frameId=first["metadata"]["frameId"]))
            await self.call(client, "pointer_pixel", error=True, **dict(click, x=1))
            self.assertEqual(self.fixture.commands, [])
            await self.call(client, "pointer_pixel", **click)
            payload = self.fixture.commands[0].split()[2]
            self.assertEqual(base64.b64decode(payload), b"click:2x1/24576x16384")
            (self.fixture.library / self.vm / "state").write_text(json.dumps({"token": "new-run"}))
            refused = await self.call(client, "pointer_pixel", error=True, **click)
            self.assertIn("run changed", refused["error"])
            log_path = self.fixture.library / self.vm / "logs/hvf/run.log"
            with log_path.open("a") as log:
                log.write("BVAGENT re-")
            fresh = await self.call(client, "screenshot", vm=self.vm)
            click["frameId"] = fresh["metadata"]["frameId"]
            with log_path.open("a") as log:
                print("READY BRIDGEVM", file=log)
            refused = await self.call(client, "pointer_pixel", error=True, **click)
            self.assertIn("restarted", refused["error"])
            self.assertEqual(len(self.fixture.commands), 1)
            fresh = await self.call(client, "screenshot", vm=self.vm)
            click["frameId"] = fresh["metadata"]["frameId"]
            reply = vmctl_fixture.reply
            with patch.object(vmctl_fixture, "reply", lambda command: (reply(command)[0], "no receipt")):
                await self.call(client, "pointer_pixel", error=True, **click)
            again = await self.call(client, "pointer_pixel", error=True, **click)
            self.assertIn("new screenshot", again["error"])
            self.assertEqual(len(self.fixture.commands), 2)

    async def test_capture_and_pixel_click_cannot_overtake_each_other(self):
        # Hold a second capture inside its inspect call. An older frame must not be
        # actionable while it runs, and a second capture must not overtake it.
        root = self.fixture.bridgevm.parent
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input") as client:
            first = await self.call(client, "screenshot", vm=self.vm)
            self.hold_inspect()
            pending = asyncio.create_task(self.call(client, "screenshot", vm=self.vm))
            try:
                async with asyncio.timeout(5):
                    while not (root / "held").exists():
                        await asyncio.sleep(.02)
                await self.call(client, "status", vm=self.vm)
                await self.call(client, "pointer_pixel", vm=self.vm, error=True, action="click",
                                frameId=first["metadata"]["frameId"], x=0, y=0)
                await self.call(client, "screenshot", vm=self.vm, error=True)
            finally:
                (root / "release").touch()
                await pending
            self.assertEqual(self.fixture.commands, [])

    def hold_inspect(self):
        script = self.fixture.bridgevm.read_text()
        self.fixture.bridgevm.write_text(script.replace(
            '    if command in ("list", "inspect"):', '''    if command == "inspect" and not (root / "held").exists():
        import time
        (root / "held").touch()
        for _ in range(250):
            if (root / "release").exists(): break
            time.sleep(.02)
    if command in ("list", "inspect"):'''))

    async def test_window_capture_uses_guest_lane_without_input_permission(self):
        self.hold_inspect()
        self.fixture.window = "123 456 1 0 1 1"
        root = self.fixture.bridgevm.parent
        target = dict(hwnd="123", pid=456)
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "windows", "--allow", "caret") as client:
            pending = asyncio.create_task(self.call(client, "screenshot", vm=self.vm, window=target))
            try:
                async with asyncio.timeout(5):
                    while not (root / "held").exists():
                        await asyncio.sleep(.02)
                await self.call(client, "windows", vm=self.vm, error=True)
                await self.call(client, "caret", vm=self.vm, error=True)
                await self.call(client, "screenshot", vm=self.vm, window=target, error=True)
                await self.call(client, "status", vm=self.vm)
                self.assertEqual(self.fixture.commands, [])
            finally:
                (root / "release").touch()
                capture = await pending
            self.assertNotIn("frameId", capture["metadata"])

    async def test_restart_after_pixel_dispatch_cannot_confirm_insertion(self):
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input") as client:
            capture = await self.call(client, "screenshot", vm=self.vm)
            click = dict(vm=self.vm, frameId=capture["metadata"]["frameId"], action="click", x=0, y=0)
            original = vmctl_fixture.reply

            def restart(command):
                with (self.fixture.library / self.vm / "logs/hvf/run.log").open("a") as log:
                    print("BVAGENT re-READY guest", file=log)
                return original(command)

            with patch.object(vmctl_fixture, "reply", restart):
                result = await self.call(client, "pointer_pixel", error=True, **click)
            self.assertIn("restarted", result["error"])
            await self.call(client, "pointer_pixel", error=True, **click)
            self.assertEqual(len(self.fixture.commands), 1)

    async def test_snapshot_cancellation_reaps_cli_and_status_is_available(self):
        root = self.fixture.library.parent
        # Match native cancellation: signal the helper and wait for cleanup before exiting.
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
import json, signal, sys, time
from pathlib import Path
root = Path(__file__).parent
if sys.argv[2] == 'snapshot-create':
    def cancel(*_):
        (root / 'cancelled').touch()
        sys.exit(143)
    signal.signal(signal.SIGTERM, cancel)
    (root / 'started').touch()
    time.sleep(12)
else:
    print(json.dumps(dict(schema='bridgevm.app-runtime.v1', complete=True, sessions=[],
                          vmID=sys.argv[3], savedConfiguration={'state': 'present'})))
''')
        async with self.client("--vm", self.vm, "--allow", "snapshot", "--allow", "lifecycle") as client:
            pending = asyncio.create_task(client.call_tool("bridgevm_snapshot_create", {"vm": self.vm}))
            async with asyncio.timeout(5):
                while not (root / "started").is_file():
                    await asyncio.sleep(.02)
            await self.call(client, "status", vm=self.vm)
            await self.call(client, "start", vm=self.vm, error=True)
            await self.call(client, "stop", vm=self.vm, error=True)
            pending.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await pending
            async with asyncio.timeout(5):
                while not (root / "cancelled").is_file():
                    await asyncio.sleep(.02)

    async def test_configured_ids_use_the_native_list_spelling_but_calls_must_be_exact(self):
        decomposed = unicodedata.normalize("NFD", self.vm)
        fullwidth = self.vm.replace("vm", "ｖｍ")
        async with self.client("--vm", decomposed, "--vm", self.vm, "--vm", fullwidth) as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(tools["bridgevm_settings"].input_schema["properties"]["vm"]["enum"], [self.vm, fullwidth])
        async with self.client("--vm", decomposed) as client:
            for wrong in (decomposed, self.vm.upper(), fullwidth):
                refused = await self.call(client, "settings", vm=wrong, error=True)
                self.assertIn("Invalid arguments or VM ID", refused["error"])
            self.assertEqual(self.fixture.calls, [])
            records = (await self.call(client, "list"))["records"]
            self.assertEqual([r["id"] for r in records], [self.vm])
            saved = await self.call(client, "settings", vm=records[0]["id"])
            self.assertEqual(saved["vmID"], self.vm)

    async def test_text_progress_stops_at_last_confirmed_scalar(self):
        original = vmctl_fixture.reply
        def lose_second(command):
            label, output = original(command)
            if command.startswith("TEXTINPUT ") and len(self.fixture.commands) == 3:
                output = "after 99 confirmed codepoints"
            return label, output

        async with self.client("--vm", self.vm, "--allow", "input") as client:
            with patch.object(vmctl_fixture, "reply", lose_second):
                result = await self.call(client, "text", vm=self.vm, text="🙂한Z", error=True)
            self.assertEqual(result["confirmedCodepoints"], 1)
            self.assertEqual(len(self.fixture.commands), 3)  # query, emoji, unconfirmed Hangul; no replay

    async def test_scoped_runtime_and_guest_round_trip(self):
        async with self.client("--vm", self.vm, "--allow", "lifecycle", "--allow", "input",
                               "--allow", "screen", "--allow", "exec", "--allow", "stop") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(tools["bridgevm_text"].input_schema["properties"]["vm"]["enum"], [self.vm])
            self.assertFalse(tools["bridgevm_exec"].annotations.read_only_hint)
            await self.call(client, "stop", vm="other-vm", error=True)
            await self.call(client, "settings", vm="other-vm", error=True)
            await self.call(client, "snapshot_create", vm=self.vm, error=True)
            await self.call(client, "pointer", vm=self.vm, action="move", x=-1, y=20, error=True)
            await self.call(client, "key", vm=self.vm, key="enter", repeat=2, error=True)
            await self.call(client, "key", vm=self.vm, key="down:ctrl", error=True)
            self.assertEqual(self.fixture.calls, [])
            inventory = await self.call(client, "list")
            self.assertEqual([r["id"] for r in inventory["records"]], [self.vm])
            status = await self.call(client, "status", vm=self.vm)
            self.assertTrue(status["sessions"][0]["guestServiceStarted"])
            for private in ("fixture-run", "fixture-app", "ownedProcess", str(self.fixture.library)):
                self.assertNotIn(private, json.dumps(status))
            await self.call(client, "pause", vm=self.vm)
            await self.call(client, "key", vm=self.vm, key="enter", error=True)
            self.assertEqual(self.fixture.commands, [])
            await self.call(client, "resume", vm=self.vm)
            await self.call(client, "wait_guest", vm=self.vm)
            await self.call(client, "key", vm=self.vm, key="enter")
            await self.call(client, "pointer", vm=self.vm, action="click", x=0, y=32767)
            await self.call(client, "scroll", vm=self.vm, ticks=-3, x=12, y=34)
            typed = await self.call(client, "text", vm=self.vm, text="한🙂")
            self.assertEqual(typed["confirmedCodepoints"], 2)
            output = await self.call(client, "exec", vm=self.vm, script="Write-Output 'fixture'")
            self.assertEqual(output["output"], vmctl_fixture.EXEC_OUTPUT)
            self.assertEqual([line.split()[0] for line in self.fixture.commands],
                             ["KEYINPUT", "POINTERINPUT", "POINTERINPUT", "INPUTCAPS", "TEXTINPUT", "TEXTINPUT", "powershell.exe"])
            decoded = [base64.b64decode(line.split()[2]).decode() for line in self.fixture.commands[:6] if "INPUT " in line]
            self.assertEqual(decoded, ["enter", "click:0x32767", "scroll:-3@12x34", "한", "🙂"])
            frame = await client.call_tool("bridgevm_screenshot", {"vm": self.vm})
            self.assertFalse(frame.is_error, frame.content[0])
            self.assertNotIn("output", frame.structured_content)
            self.assertEqual(frame.structured_content["metadata"]["width"], 2)
            self.assertTrue(base64.b64decode(frame.content[1].data).startswith(b"\x89PNG\r\n\x1a\n"))
            region = dict(x=1, y=0, width=1, height=1)
            tile = await client.call_tool("bridgevm_screenshot", {"vm": self.vm, "crop": region})
            self.assertFalse(tile.is_error, tile.content[0])
            meta = tile.structured_content["metadata"]
            self.assertEqual([meta[k] for k in ("sourceWidth", "sourceHeight", "cropX", "cropY", "width", "height")],
                             [2, 1, 1, 0, 1, 1])
            self.assertEqual(base64.b64decode(tile.content[1].data)[16:24], (1).to_bytes(4, "big") * 2)
            for crop in (dict(region, x=2), dict(region, width=0), dict(region, x=1.0),
                         dict(region, extra=True), {"x": 1}):
                await self.call(client, "screenshot", vm=self.vm, crop=crop, error=True)
            await self.call(client, "stop", vm=self.vm)
            await self.call(client, "start", vm=self.vm)
            await self.call(client, "wait_guest", vm=self.vm)


if __name__ == "__main__":
    unittest.main()
