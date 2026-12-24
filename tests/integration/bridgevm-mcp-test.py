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
            ("network", dict(networkEnabled=True), "Private words", generic),
        )
        async with self.client("--vm", self.vm, "--allow", "network", "--allow", "retina", "--allow", "auto-start") as client:
            for group, args, reason, error in cases:
                with self.subTest(group=group, reason=reason):
                    reply.write_text(json.dumps(dict(args, schema=f"bridgevm.app-set-{group}.v1", scope="saved-configuration",
                                                     vmID=self.vm, complete=False, changed=False, unavailableReason=reason)))
                    data = await self.call(client, "set_" + group.replace("-", "_"), vm=self.vm, error=True, **args)
                    self.assertEqual(data["error"], error)
                    self.assertEqual(data.get("unavailableReason"), None if " " in reason else reason)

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

    async def test_status_reports_only_known_audio_startup_on_active_owned_sessions(self):
        private = str(self.fixture.library / "private.log")
        process = dict(token="private-token", processID=4242)
        active = dict(ownership="owned", connectionState="connected", ownedProcess=process,
                      audioOutputStartup="started", audioOutputReplacementFailed=True,
                      logPath=private, futureField={"log": private})
        modes = ("not-requested", "requested", "started", "failed")
        sessions = [dict(active, audioOutputStartup=mode) for mode in modes]
        sessions.append(dict(active, connectionState="booting", audioOutputStartup="requested"))
        sessions.extend(dict(active, audioOutputReplacementFailed=value) for value in
                        (False, None, 1, "true", private, [True], {"log": private}))
        sessions.append({key: value for key, value in active.items() if key != "audioOutputReplacementFailed"})
        started_end = len(sessions)
        sessions.extend(dict(active, audioOutputStartup=value) for value in
                        (None, True, 1, "Started", "started\n", private, ["started"], {"log": private}))
        sessions.extend(dict(active, **change) for change in (
            dict(ownership="attached-observation"), dict(ownership="not-observed"),
            dict(ownership="owned-exit-observed"), dict(connectionState="stopped"),
            dict(connectionState="stopping"), dict(connectionState="timedOut"), dict(pendingStart=True),
            dict(lastOwnedExit=dict(process=process, reason="exit", status=0)),
            dict(lastOwnedExit=dict(process=dict(process, token="older"))), dict(lastOwnedExit={}),
        ))
        sessions.append(dict(ownership="owned", connectionState="connected", ownedProcess=process))
        self.fixture.bridgevm.with_name("report").write_text(json.dumps(self.status_report(sessions)))
        async with self.client() as client:
            data = await self.call(client, "status", vm=self.vm)
        rows = data["sessions"]
        self.assertEqual(len(rows), len(sessions))
        self.assertEqual([row.get("audioOutputStartup") for row in rows[:5]], [*modes, "requested"])
        for row in rows[5:started_end]:
            self.assertEqual(row["audioOutputStartup"], "started")
        for row in rows[started_end:]:
            self.assertNotIn("audioOutputStartup", row)
        self.assertIs(rows[2].get("audioOutputReplacementFailed"), True)
        for row in rows[:2] + rows[3:]:
            self.assertNotIn("audioOutputReplacementFailed", row)
        self.assertNotIn("private", json.dumps(data))
        self.assertEqual(self.fixture.commands, [])

    async def test_status_distinguishes_the_virtio_device_from_graphics_mode(self):
        active = dict(ownership="owned", connectionState="connected", graphicsMode="basic-3d-off",
                      ownedProcess=dict(token="private", processID=4242))
        sessions = [dict(active, virtioGPUDevicePresent=v) for v in (False, True, 1, "private", None)]
        sessions += [active, dict(active, ownership="attached-observation", virtioGPUDevicePresent=True),
                     dict(active, pendingStart=True, virtioGPUDevicePresent=False),
                     dict(active, connectionState="stopped", virtioGPUDevicePresent=True)]
        self.fixture.bridgevm.with_name("report").write_text(json.dumps(self.status_report(sessions)))
        async with self.client() as client:
            rows = (await self.call(client, "status", vm=self.vm))["sessions"]
        self.assertIs(rows[0].get("virtioGPUDevicePresent"), False)
        self.assertIs(rows[1].get("virtioGPUDevicePresent"), True)
        for row in rows[2:]:
            self.assertNotIn("virtioGPUDevicePresent", row)
        self.assertNotIn("private", json.dumps(rows))
        self.assertEqual(self.fixture.commands, [])

    def status_report(self, sessions):
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
import json, sys
from pathlib import Path
root = Path(__file__).parent
report = json.loads((root / 'report').read_text())
assert sys.argv[1:] == ['app', 'status', report['vmID'], '--library', str(root / 'library'), '--json']
with (root / 'calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
print(json.dumps(report))
''')
        return dict(schema="bridgevm.app-runtime.v1", scope="app-observation", vmID=self.vm,
                    libraryPath=str(self.fixture.library), complete=True, runtimeState="observed",
                    savedConfiguration=dict(state="present", digest="a" * 64), observedAt=1,
                    appInstanceID="AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", sessions=sessions)

    async def test_status_distinguishes_runner_exits_without_exposing_process_identity(self):
        process = dict(token="11111111-2222-3333-4444-555555555555", processID=4242)
        stopped = dict(ownership="owned-exit-observed", configurationMatch="same", connectionState="stopped")
        session = dict(stopped, acceptedConfigurationDigest="a" * 64)
        report = self.status_report([session])

        async with self.client("--vm", self.vm) as client:
            async def observe():
                self.fixture.bridgevm.with_name("report").write_text(json.dumps(report))
                before = len(self.fixture.calls)
                data = await self.call(client, "status", vm=self.vm)
                self.assertEqual(len(self.fixture.calls), before + 1)
                for private in (process["token"], "4242", report["appInstanceID"], "a" * 64, str(self.fixture.library)):
                    self.assertNotIn(private, json.dumps(data))
                return data["sessions"][0]

            for reason, status in (("exit", 0), ("exit", 23), ("uncaughtSignal", 15)):
                outcome = dict(reason=reason, status=status)
                session["lastOwnedExit"] = dict(outcome, process=process, logPath=str(self.fixture.library))
                self.assertEqual(await observe(), dict(stopped, lastOwnedExit=outcome))
            for reason, status in ((str(self.fixture.library), 1), ("exit", process["token"]), ("exit", True)):
                session["lastOwnedExit"] = dict(process=process, reason=reason, status=status)
                self.assertNotIn("lastOwnedExit", await observe())
            # A retained exit can predate a pending start or an attachment.
            signal = dict(reason="uncaughtSignal", status=15)
            session["lastOwnedExit"] = dict(signal, process=process)
            session["pendingStart"] = True
            self.assertNotIn("lastOwnedExit", await observe())
            del session["pendingStart"]
            session.update(ownership="attached-observation", connectionState="booting", graphicsMode="unverified")
            self.assertNotIn("lastOwnedExit", await observe())
            # The owned runner can exit before teardown finishes. PID alone is not identity.
            session.update(ownership="owned", connectionState="timedOut", graphicsMode="basic-3d-off", ownedProcess=process)
            self.assertEqual((await observe())["lastOwnedExit"], signal)
            session["ownedProcess"] = dict(process, token="22222222-2222-3333-4444-555555555555")
            self.assertNotIn("lastOwnedExit", await observe())
            del session["lastOwnedExit"]
            self.assertNotIn("lastOwnedExit", await observe())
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
                verb, request = command.split()
                if verb == "INPUTCAPS":
                    return command, (f"BVINPUT_CAPS {request} 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\n"
                                     f"| BVINPUT_TEXT {request} CARET\n| private")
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
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["INPUTCAPS", "CARET"] * 3)
            self.assertEqual(len({c.split()[1] for c in self.fixture.commands}), 6)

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

    async def test_standard_automation_paths_are_only_a_retained_runner_observation(self):
        active = dict(ownership="owned", connectionState="connected", standardAutomationPaths=False,
                      ownedProcess=dict(token="private", processID=4242), evidenceDir="private")
        sessions = [dict(active, connectionState=state) for state in ("booting", "connected", "stopping", "timedOut")]
        sessions.extend(dict(active, **fields) for fields in (
            dict(standardAutomationPaths="private"), dict(ownership="attached-observation"),
            dict(connectionState="stopped"), dict(pendingStart=True), dict(lastOwnedExit=dict(process=active["ownedProcess"])),
        ))
        self.fixture.bridgevm.with_name("report").write_text(json.dumps(self.status_report(sessions)))
        async with self.client() as client:
            rows = (await self.call(client, "status", vm=self.vm))["sessions"]
        self.assertNotIn("private", json.dumps(rows))
        self.assertEqual([r.get("standardAutomationPaths") for r in rows], [False] * 4 + [None] * 5)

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
            await self.call(client, "frame_size", vm=self.vm, error=True)  # Older owner doesn't confirm paths.
            state.write_text(json.dumps(dict(original, standardAutomationPaths=True)))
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

    async def test_screen_only_captures_can_overlap_but_only_the_latest_grants_a_baseline(self):
        self.hold_inspect()
        root = self.fixture.bridgevm.parent
        async with self.client("--vm", self.vm, "--allow", "screen") as client:
            pending = asyncio.create_task(self.call(client, "screenshot", vm=self.vm))
            try:
                async with asyncio.timeout(5):
                    while not (root / "held").exists():
                        await asyncio.sleep(.02)
                newer = await self.call(client, "screenshot", vm=self.vm)
                self.assertIn("changeId", newer["metadata"])
            finally:
                (root / "release").touch()
                earlier = await pending
            self.assertNotIn("changeId", earlier["metadata"])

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
            for bad in (dict(vm="other-vm"), dict(hwnd="123\n"), dict(pid=True), dict(hwnd=str(2**63)), dict(action="click")):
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
            self.assertEqual(data["buttons"][0]["automationId"], "num7Button")
            self.assertNotIn("title", json.dumps(data))
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["WINLIST", "PING", "WINLIST"])
            with patch.object(vmctl_fixture, "reply", lambda c: (c, "private diagnostic")):
                failed = await self.call(client, "controls", error=True, **target)
            self.assertNotIn("private", json.dumps(failed))
            self.assertNotIn("buttons", failed)

    async def test_focus_requires_both_permissions_and_a_fresh_foreground_observation(self):
        target = dict(vm=self.vm, hwnd="123", pid=456)
        for group in ("windows", "focus"):
            async with self.client("--vm", self.vm, "--allow", group) as client:
                self.assertNotIn("bridgevm_focus_window", [t.name for t in (await client.list_tools()).tools])
        async with self.client("--vm", self.vm, "--allow", "windows", "--allow", "focus",
                               "--allow", "screen", "--allow", "input") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertTrue(tools["bridgevm_focus_window"].annotations.destructive_hint)
            await self.call(client, "focus_window", error=True, **dict(target, hwnd="123\n"))
            self.assertEqual(self.fixture.commands, [])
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
            self.assertEqual(len(requests), 4)
            for command in requests:
                self.assertRegex(command, r"^WINRESTORE focus:123:456:[a-f0-9-]{36}$")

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
            self.assertEqual(sum(c.startswith("POINTERINPUT ") for c in self.fixture.commands), 1)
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
            button, = [b for b in info["buttons"] if b["automationId"] == "num7Button"]
            meta = (await self.call(client, "screenshot", vm=self.vm, window=target))["metadata"]
            self.assertEqual(info["window"], dict(meta["window"], x=meta["cropX"], y=meta["cropY"],
                                                 width=meta["width"], height=meta["height"]))
            x = button["x"] + button["width"] // 2 - meta["cropX"]
            y = button["y"] + button["height"] // 2 - meta["cropY"]
            self.assertEqual((x, y), (30, 20))
            await self.call(client, "pointer_pixel", vm=self.vm, frameId=meta["frameId"], action="click", x=x, y=y)
            self.assertEqual(base64.b64decode(self.fixture.commands[-1].split()[2]),
                             b"click:1024x768/1616x1301@123:456:20,10,800,600")
            self.assertIn("subtract cropX and cropY", tools["bridgevm_controls"].description)

    async def test_doubleclick_is_one_batch_and_keeps_the_window_hit_guard(self):
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "windows", "--allow", "input") as client:
            point = dict(vm=self.vm, action="doubleclick", x=0, y=0)
            inserted = await self.call(client, "pointer", **point)
            self.assertEqual(inserted["insertedEvents"], 4)
            self.fixture.window = "123 456 1 0 1 1"
            shot = await self.call(client, "screenshot", vm=self.vm, window=dict(hwnd="123", pid=456))
            point["frameId"] = shot["metadata"]["frameId"]
            inserted = await self.call(client, "pointer_pixel", **point)
            self.assertEqual(inserted["insertedEvents"], 4)
            # A single-click receipt is not enough, and consumes the frame on failure.
            reply = vmctl_fixture.reply
            def partial(command):
                label, _ = reply(command)
                return label, f"BVINPUT_INSERTED {command.split()[1]} 2"
            with patch.object(vmctl_fixture, "reply", partial):
                refused = await self.call(client, "pointer_pixel", error=True, **point)
                self.assertIn("not replayed", refused["error"])
            await self.call(client, "pointer_pixel", error=True, **point)
            guarded = b"doubleclick:2x1/24576x16384@123:456:1,0,1,1"
            self.assertEqual([base64.b64decode(c.split()[2]) for c in self.fixture.commands if c.startswith("POINTERINPUT ")],
                             [b"doubleclick:0x0", guarded, guarded])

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
            refused = await self.call(client, tool, error=True, **drag)  # The fixture's older Guest Tools.
            self.assertIn("Guest Tools", refused["error"])
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["INPUTCAPS"])

            original = vmctl_fixture.reply
            receipt = "BVINPUT_INSERTED {} 14"

            def reply(command):
                verb, request, *_ = command.split()
                if verb == "INPUTCAPS":
                    return command, (f"BVINPUT_CAPS {request} 3 TEXTINPUT KEYINPUT POINTERINPUT 65536\n"
                                     f"| BVINPUT_POINTER {request} DRAG")
                if verb == "POINTERINPUT":
                    return f"{verb} {request}", receipt.format(request)
                return original(command)

            with patch.object(vmctl_fixture, "reply", reply):
                drag = await target()
                self.assertEqual((await self.call(client, tool, **drag))["insertedEvents"], 14)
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
                receipt = "BVINPUT_INSERTED {} 5"
                drag = await target()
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

    async def test_command_key_is_a_separate_save_with_an_exact_mode_receipt(self):
        async with self.client("--vm", self.vm, "--allow", "input", "--allow", "resolution", "--allow", "resources") as client:
            await self.call(client, "set_command_key", vm=self.vm, commandKeyMode="mac", error=True)
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
from pathlib import Path
import json, sys
_, app, cmd, vm, option, mode, library, root, output = sys.argv
assert (app, cmd, option, library, output) == ('app', 'set-command-key', '--command-key', '--library', '--json')
assert root == str(Path(__file__).parent / 'library')
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
reply = json.loads(Path(__file__).with_name('reply').read_text())
print(json.dumps(reply))
sys.exit(0 if reply['complete'] else 1)
''')
        async with self.client("--vm", self.vm, "--allow", "command-key") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            tool = tools["bridgevm_set_command_key"]
            self.assertTrue(tool.annotations.destructive_hint)
            self.assertFalse(tool.annotations.read_only_hint)
            self.assertEqual(tool.input_schema["properties"]["commandKeyMode"]["enum"], ["mac", "windows"])
            for name in ("key", "text", "pointer", "set_resolution", "start", "stop"):
                self.assertNotIn("bridgevm_" + name, tools)
            for bad in (None, True, "Mac", "win", "mac "):
                await self.call(client, "set_command_key", vm=self.vm, commandKeyMode=bad, error=True)
            await self.call(client, "set_command_key", vm=self.vm, error=True)
            await self.call(client, "set_command_key", vm="other-vm", commandKeyMode="mac", error=True)
            self.assertEqual(self.fixture.calls, [])

            reply = self.fixture.bridgevm.with_name("reply")
            receipt = dict(schema="bridgevm.app-set-command-key.v1", scope="saved-configuration", vmID=self.vm,
                           complete=True, changed=True, commandKeyMode="windows", savedDigest="private")
            for mode, changed in (("windows", True), ("mac", True), ("mac", False)):
                reply.write_text(json.dumps(dict(receipt, commandKeyMode=mode, changed=changed)))
                result = await self.call(client, "set_command_key", vm=self.vm, commandKeyMode=mode)
                self.assertEqual(result["commandKeyMode"], mode)
                self.assertIs(result["changed"], changed)
                self.assertNotIn("savedDigest", result)
            mismatches = (dict(commandKeyMode="mac"), dict(commandKeyMode=None), dict(changed=1),
                          dict(vmID="other-vm"), dict(schema="bridgevm.app-set-resolution.v1"), dict(scope="live"))
            for overrides in mismatches:
                reply.write_text(json.dumps(dict(receipt, **overrides)))
                failure = await self.call(client, "set_command_key", vm=self.vm, commandKeyMode="windows", error=True)
                self.assertNotIn("commandKeyMode", failure)
            # Pending app changes can prevent saving even the default. Never infer success from the mode.
            reply.write_text(json.dumps(dict(receipt, commandKeyMode="mac", complete=False, changed=False,
                                             unavailableReason="pendingSetting")))
            refused = await self.call(client, "set_command_key", vm=self.vm, commandKeyMode="mac", error=True)
            self.assertEqual(refused["unavailableReason"], "pendingSetting")
            self.assertIs(refused["changed"], False)
            receipt.pop("changed")
            reply.write_text(json.dumps(dict(receipt, complete=False, unavailableReason="unconfirmed")))
            uncertain = await self.call(client, "set_command_key", vm=self.vm, commandKeyMode="windows", error=True)
            self.assertNotIn("changed", uncertain)
            self.assertIn("bridgevm_settings", uncertain["error"])
            expected = ["windows", "mac", "mac"] + ["windows"] * len(mismatches) + ["mac", "windows"]
            self.assertEqual([call[4] for call in self.fixture.calls], expected)
            self.assertEqual(self.fixture.commands, [])

    async def test_hardware_cursor_saves_a_preference_without_pointer_access(self):
        args = dict(vm=self.vm, hardwareCursorEnabled=True)
        async with self.client("--vm", self.vm, "--allow", "retina", "--allow", "input") as client:
            await self.call(client, "set_hardware_cursor", error=True, **args)
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
from pathlib import Path
import json, sys
_, app, cmd, vm, flag, state, library, root, output = sys.argv
assert (app, cmd, flag, library, output) == ('app', 'set-hardware-cursor', '--hardware-cursor', '--library', '--json')
assert root == str(Path(__file__).parent / 'library') and state in ('on', 'off')
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
print(json.dumps(dict(schema='bridgevm.app-set-hardware-cursor.v1', vmID=vm, scope='saved-configuration',
                      hardwareCursorEnabled=True, complete=True, changed=True, savedDigest='private')))
''')
        async with self.client("--vm", self.vm, "--allow", "hardware-cursor") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual([k for k, t in tools.items() if not t.annotations.read_only_hint],
                             ["bridgevm_set_hardware_cursor"])
            self.assertNotIn("bridgevm_screenshot", tools)
            for bad in (1, "on", None):
                await self.call(client, "set_hardware_cursor", vm=self.vm, hardwareCursorEnabled=bad, error=True)
            self.assertEqual(self.fixture.calls, [])
            saved = await self.call(client, "set_hardware_cursor", **args)
            self.assertIs(saved["hardwareCursorEnabled"], True)
            self.assertIs(saved["changed"], True)
            self.assertNotIn("hardwareCursor", saved)
            self.assertNotIn("savedDigest", saved)
            mismatch = await self.call(client, "set_hardware_cursor", vm=self.vm, hardwareCursorEnabled=False, error=True)
            self.assertNotIn("changed", mismatch)
            self.assertEqual([call[4] for call in self.fixture.calls], ["on", "off"])
            self.assertEqual(self.fixture.commands, [])

    async def test_retina_grant_echo_and_three_saved_states(self):
        async with self.client("--vm", self.vm, "--allow", "resolution", "--allow", "input", "--allow", "auto-start") as client:
            await self.call(client, "set_retina", vm=self.vm, retinaEnabled=True, error=True)
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
from pathlib import Path
import json, sys
_, app, cmd, vm, *flags, library, root, output = sys.argv
assert (app, library, root, output) == ('app', '--library', str(Path(__file__).parent / 'library'), '--json')
assert (cmd == 'settings' and not flags) or (cmd == 'set-retina' and flags in (['--retina', 'on'], ['--retina', 'off']))
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
reply = json.loads(Path(__file__).with_name('reply').read_text())
print(json.dumps(reply))
sys.exit(0 if reply.get('complete', True) else 1)
''')
        async with self.client("--vm", self.vm, "--allow", "retina") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            tool = tools["bridgevm_set_retina"]
            self.assertTrue(tool.annotations.destructive_hint)
            self.assertEqual(tool.input_schema["properties"]["retinaEnabled"], {"type": "boolean"})
            self.assertIn("retinaResolution", tool.description)
            self.assertEqual([n for n, t in tools.items() if not t.annotations.read_only_hint], [tool.name])
            for bad in (None, 0, 1, "on", "false"):
                await self.call(client, "set_retina", vm=self.vm, retinaEnabled=bad, error=True)
            await self.call(client, "set_retina", vm=self.vm, retinaResolution=True, error=True)
            await self.call(client, "set_retina", vm="other-vm", retinaEnabled=True, error=True)
            self.assertEqual(self.fixture.calls, [])

            reply = self.fixture.bridgevm.with_name("reply")
            receipt = dict(schema="bridgevm.app-set-retina.v1", scope="saved-configuration", vmID=self.vm,
                           complete=True, retinaEnabled=True, savedDigest="private")
            for requested, saved in ((False, None), (True, True), (False, False)):
                reply.write_text(json.dumps(dict(receipt, retinaEnabled=requested, changed=saved is not None)))
                result = await self.call(client, "set_retina", vm=self.vm, retinaEnabled=requested)
                self.assertIs(result["retinaEnabled"], requested)
                self.assertIs(result["changed"], saved is not None)
                self.assertNotIn("retinaResolution", result)
                self.assertNotIn("private", str(result))
                settings = dict(schema="bridgevm.app-settings.v1", scope="saved-configuration", vmID=self.vm)
                if saved is not None:
                    settings["retinaResolution"] = saved
                reply.write_text(json.dumps(settings))
                readback = await self.call(client, "settings", vm=self.vm)
                self.assertEqual("retinaResolution" in readback, saved is not None)
                self.assertIs(readback.get("retinaResolution"), saved)
            for echo in (False, 1):
                reply.write_text(json.dumps(dict(receipt, retinaEnabled=echo, changed=True)))
                mismatch = await self.call(client, "set_retina", vm=self.vm, retinaEnabled=True, error=True)
                self.assertNotIn("retinaEnabled", mismatch)
            reply.write_text(json.dumps(dict(receipt, complete=False, changed=False, unavailableReason="busy")))
            refused = await self.call(client, "set_retina", vm=self.vm, retinaEnabled=True, error=True)
            self.assertIs(refused["changed"], False)
            self.assertEqual(refused["unavailableReason"], "busy")
            reply.write_text(json.dumps(dict(receipt, complete=False, unavailableReason="unconfirmed")))
            uncertain = await self.call(client, "set_retina", vm=self.vm, retinaEnabled=True, error=True)
            self.assertNotIn("changed", uncertain)
            self.assertIn("bridgevm_settings", uncertain["error"])
            self.assertEqual([c[4] if c[1] == "set-retina" else c[1] for c in self.fixture.calls],
                             ["off", "settings", "on", "settings", "off", "settings", "on", "on", "on", "on"])
            self.assertEqual(self.fixture.commands, [])

    async def test_startup_resolution_is_separate_from_live_resize_and_checks_the_mode(self):
        async with self.client("--vm", self.vm, "--allow", "input", "--allow", "resources") as client:
            self.assertNotIn("bridgevm_set_resolution", [t.name for t in (await client.list_tools()).tools])
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
from pathlib import Path
import json, sys
_, app, cmd, vm, option, mode, library, root, output = sys.argv
assert (app, cmd, option, library, output) == ('app', 'set-resolution', '--resolution', '--library', '--json')
assert root == str(Path(__file__).parent / 'library')
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
print(json.dumps(dict(schema='bridgevm.app-set-resolution.v1', scope='saved-configuration', vmID=vm,
                      guestResolution='auto' if mode == '1920x1080' else mode, complete=True, changed=True,
                      savedDigest='private', displayWidth=1440)))
''')
        async with self.client("--vm", self.vm, "--allow", "resolution") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertTrue(tools["bridgevm_set_resolution"].annotations.destructive_hint)
            self.assertNotIn("bridgevm_resize", tools)
            self.assertNotIn("bridgevm_set_resources", tools)
            for bad in (None, "", "AUTO", "1280x720", "3034x1862", True):
                await self.call(client, "set_resolution", vm=self.vm, guestResolution=bad, error=True)
            await self.call(client, "set_resolution", vm=self.vm, error=True)
            await self.call(client, "set_resolution", vm="other", guestResolution="auto", error=True)
            self.assertEqual(self.fixture.calls, [])
            for mode in ("2560x1600", "auto"):
                saved = await self.call(client, "set_resolution", vm=self.vm, guestResolution=mode)
                self.assertEqual(saved["guestResolution"], mode)
                self.assertIs(saved["changed"], True)
                self.assertNotIn("displayWidth", saved)
                self.assertNotIn("savedDigest", saved)
            await self.call(client, "set_resolution", vm=self.vm, guestResolution="1920x1080", error=True)
            self.assertEqual([call[4] for call in self.fixture.calls], ["2560x1600", "auto", "1920x1080"])

    async def test_auto_start_is_not_granted_by_lifecycle_or_other_settings(self):
        async with self.client("--vm", self.vm, "--allow", "resources", "--allow", "network",
                               "--allow", "lifecycle", "--allow", "durability") as client:
            await self.call(client, "set_auto_start", vm=self.vm, startWithBridgeVM=True, error=True)
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
from pathlib import Path
import json, sys
_, app, cmd, vm, option, state, library, root, output = sys.argv
assert (app, cmd, option, library, output) == ('app', 'set-auto-start', '--auto-start', '--library', '--json')
assert root == str(Path(__file__).parent / 'library') and state in ('on', 'off')
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
print(json.dumps(dict(schema='bridgevm.app-set-auto-start.v1', scope='saved-configuration', vmID=vm,
                      startWithBridgeVM=False, complete=True, changed=True, savedDigest='private')))
''')
        async with self.client("--vm", self.vm, "--allow", "auto-start") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertTrue(tools["bridgevm_set_auto_start"].annotations.destructive_hint)
            self.assertNotIn("bridgevm_start", tools)
            for value in ("off", 0, None):
                await self.call(client, "set_auto_start", vm=self.vm, startWithBridgeVM=value, error=True)
            self.assertEqual(self.fixture.calls, [])
            saved = await self.call(client, "set_auto_start", vm=self.vm, startWithBridgeVM=False)
            self.assertIs(saved["startWithBridgeVM"], False)
            self.assertIs(saved["changed"], True)
            self.assertNotIn("savedDigest", saved)
            await self.call(client, "set_auto_start", vm=self.vm, startWithBridgeVM=True, error=True)
            self.assertEqual([call[4] for call in self.fixture.calls], ["off", "on"])

    async def test_durability_requires_explicit_permission_and_exact_receipt(self):
        args = dict(vm=self.vm, durableDiskWritesEnabled=True)
        async with self.client("--vm", self.vm, "--allow", "resources", "--allow", "network") as client:
            await self.call(client, "set_durable_disk_writes", error=True, **args)
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
from pathlib import Path
import json, sys
_, app, cmd, vm, option, state, library, root, output = sys.argv
assert (app, cmd, option, library, output) == ('app', 'set-durable-disk-writes', '--durable-disk-writes', '--library', '--json')
assert root == str(Path(__file__).parent / 'library') and state in ('on', 'off')
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
print(json.dumps(dict(schema='bridgevm.app-set-durable-disk-writes.v1', scope='saved-configuration', vmID=vm,
                      durableDiskWritesEnabled=True, complete=True, changed=False, savedDigest='private')))
''')
        async with self.client("--vm", self.vm, "--allow", "durability") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertTrue(tools["bridgevm_set_durable_disk_writes"].annotations.destructive_hint)
            self.assertNotIn("bridgevm_set_network", tools)
            for value in ("on", 1, None):
                await self.call(client, "set_durable_disk_writes", vm=self.vm, durableDiskWritesEnabled=value, error=True)
            self.assertEqual(self.fixture.calls, [])
            saved = await self.call(client, "set_durable_disk_writes", **args)
            self.assertIs(saved["durableDiskWritesEnabled"], True)
            self.assertIs(saved["changed"], False)
            self.assertNotIn("savedDigest", saved)
            await self.call(client, "set_durable_disk_writes", vm=self.vm, durableDiskWritesEnabled=False, error=True)
            self.assertEqual([call[4] for call in self.fixture.calls], ["on", "off"])

    async def test_network_requires_its_own_permission_and_matching_boolean(self):
        async with self.client("--vm", self.vm, "--allow", "resources", "--allow", "lifecycle") as client:
            await self.call(client, "set_network", vm=self.vm, networkEnabled=True, error=True)
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
from pathlib import Path
import json, sys
_, app, command, vm, option, state, library, root, output = sys.argv
assert (app, command, option, library, output) == ('app', 'set-network', '--network', '--library', '--json')
assert root == str(Path(__file__).parent / 'library') and state in ('on', 'off')
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
print(json.dumps(dict(schema='bridgevm.app-set-network.v1', scope='saved-configuration', vmID=vm,
                      networkEnabled=False, complete=True, changed=True, configPath='/private/path')))
''')
        async with self.client("--vm", self.vm, "--allow", "network") as client:
            await self.call(client, "start", vm=self.vm, error=True)
            for value in ("off", 0, None):
                await self.call(client, "set_network", vm=self.vm, networkEnabled=value, error=True)
            await self.call(client, "set_network", vm="other-vm", networkEnabled=True, error=True)
            self.assertEqual(self.fixture.calls, [])
            saved = await self.call(client, "set_network", vm=self.vm, networkEnabled=False)
            self.assertIs(saved["networkEnabled"], False)
            self.assertNotIn("configPath", saved)
            await self.call(client, "set_network", vm=self.vm, networkEnabled=True, error=True)
            self.assertEqual([call[4] for call in self.fixture.calls], ["off", "on"])

    async def test_resources_require_separate_permission_and_a_matching_save_receipt(self):
        values = dict(vm=self.vm, cpuCount=2, memoryMiB=4096)
        async with self.client("--vm", self.vm, "--allow", "lifecycle") as client:
            await self.call(client, "set_resources", error=True, **values)
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
from pathlib import Path
import json, sys
cmd, vm, flags = sys.argv[1:3], sys.argv[3], sys.argv[4:]
assert cmd == ['app', 'set-resources'] and flags[::2][:2] == ['--cpus', '--memory-mib']
assert flags[4:] == ['--library', str(Path(__file__).parent / 'library'), '--json']
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
cpus = int(flags[1])
reply = dict(schema='bridgevm.app-set-resources.v1', scope='saved-configuration', vmID=vm,
             cpuCount=cpus, memoryMiB=int(flags[3]), complete=True, changed=True, configPath='/private/path')
if cpus == 3:
    reply.update(complete=False, unavailableReason='unconfirmed')
    del reply['changed']
if cpus == 4:
    reply['memoryMiB'] = 2048
if cpus == 5:
    reply.update(complete=False, changed=False, unavailableReason='hostResourceLimit',
                 maximumCPUCount=4, memoryChoicesMiB=[2048, 4096, 6144])
    print(json.dumps(reply))
    sys.exit(2)
print(json.dumps(reply))
sys.exit(0 if reply['complete'] else 1)
''')
        async with self.client("--vm", self.vm, "--allow", "resources") as client:
            await self.call(client, "start", vm=self.vm, error=True)
            await self.call(client, "set_resources", vm=self.vm, cpuCount=2, error=True)
            await self.call(client, "set_resources", error=True, **dict(values, vm="other-vm"))
            self.assertEqual(self.fixture.calls, [])
            saved = await self.call(client, "set_resources", **values)
            self.assertIs(saved["changed"], True)
            self.assertNotIn("configPath", saved)
            unknown = await self.call(client, "set_resources", error=True, **dict(values, cpuCount=3))
            self.assertEqual(unknown["unavailableReason"], "unconfirmed")
            self.assertNotIn("changed", unknown)
            await self.call(client, "set_resources", error=True, **dict(values, cpuCount=4))
            limit = await self.call(client, "set_resources", error=True, **dict(values, cpuCount=5))
            self.assertEqual(limit["unavailableReason"], "hostResourceLimit")
            self.assertIs(limit["changed"], False)
            self.assertEqual(limit["maximumCPUCount"], 4)
            self.assertEqual(limit["memoryChoicesMiB"], [2048, 4096, 6144])
            self.assertNotIn("configPath", limit)
            self.assertEqual(len(self.fixture.calls), 4)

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
