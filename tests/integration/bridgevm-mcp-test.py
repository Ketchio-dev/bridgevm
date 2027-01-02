"""Exercise a real MCP stdio connection and the actual vmctl guest client, without a VM."""
import asyncio
import base64
from contextlib import ExitStack
import json
from pathlib import Path
import re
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
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(set(tools), {"bridgevm_list", "bridgevm_status", "bridgevm_wait_guest"})
            self.assertTrue(all(t.annotations.read_only_hint for t in tools.values()))
            self.assertIn("vm", tools["bridgevm_status"].input_schema["required"])
            vms = (await self.call(client, "list"))["vms"]
            self.assertEqual([vm["id"] for vm in vms], list(vmctl_fixture.IDS))
            self.assertNotIn("bundlePath", vms[0])
            for command in ("power", "screenshot", "exec", "snapshot_create", "text"):
                await self.call(client, command, vm=self.vm, error=True)
            await self.call(client, "status", error=True)
            await self.call(client, "status", vm="--help", error=True)
            await self.call(client, "status", vm=self.vm, library="/tmp", error=True)
            self.assertEqual(len(self.fixture.calls), 1)
            ready = await self.call(client, "status", vm=self.vm, about="readiness")
            self.assertEqual(ready, dict(ok=True, launchReady=True, suspendStatePresent=False, launchBlockers=[]))
            saved = await self.call(client, "status", vm=self.vm, about="settings")
            self.assertEqual(saved, dict(ok=True, displayWidth=1280, displayHeight=800, networkEnabled=False,
                                         hardwareCursor=True, sharedFolderConfigured=True, sharedFolderDirection="mac-to-windows",
                                         additionalMacFolderCount=2,
                                         dataDiskCount=2, portForwardCount=1, installerISOConfigured=False,
                                         secondDisplayEnabled=True, gamepadEnabled=True, cameraEnabled=True,
                                         libraryScreenPreviewEnabled=False))
            snapshots = await self.call(client, "status", vm=self.vm, about="snapshots")
            self.assertEqual(snapshots["snapshots"], [{"id": "20261212-120000.snapshot", "live": False, "date": "2026-12-12T12:00:00Z"}])
        refused = await asyncio.to_thread(subprocess.run, [sys.executable, SERVER, "--allow", "input"],
                                          capture_output=True, timeout=10)
        self.assertEqual(refused.returncode, 2)
        self.assertIn(b"--vm", refused.stderr)

    def recorded_app(self, exit_code=0):
        """Record each invocation and return the report saved by the caller."""
        self.fixture.bridgevm.write_text(f"#!{sys.executable}\n" + r'''
import json, sys
from pathlib import Path
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
print(Path(__file__).with_name('reply').read_text())
''' + f"sys.exit({exit_code})\n")
        return self.fixture.bridgevm.with_name("reply")

    def refusing_app(self):
        return self.recorded_app(exit_code=1)

    async def test_refused_lifecycle_actions_pass_on_the_app_sentence_but_no_host_detail(self):
        reply = self.refusing_app()
        folder = str(self.fixture.library / self.vm)
        generic = "BridgeVM couldn't do this. Read bridgevm_status; if it doesn't help, the user must check the VM in BridgeVM."
        gone = "This VM is not running in the app; check `bridgevm app status`."
        observed = "The app only observes this VM and cannot stop it; shut it down from the app's VM window."
        preparing = "BridgeVM is still preparing to start this VM. Wait until it starts, then try again."
        closing = "The previous Windows session is still closing its files. Try starting it again in a moment."
        replaced = "BridgeVM was reopened or got another start of this VM. Check `bridgevm app status`, then try again."
        unknown = f"No VM has the ID “{self.vm}” in this library. Run `bridgevm app list` to find its ID."
        launch = "BridgeVM couldn’t start the VM process, so quit and reopen BridgeVM and try again."
        no_3d = "Windows can’t be suspended with 3D graphics on. It is still running."
        only = "Only a running VM started by this app can be paused, resumed or suspended."
        see = "see bridgevm_list and bridgevm_status"
        cases = (  # command, native reason, error
            ("start", closing, closing),
            ("start", unknown, unknown.replace("Run `bridgevm app list`", see)),
            ("start", replaced, replaced.replace("`bridgevm app status`", "bridgevm_status")),
            # The only native sentence that carries a raw system error, on its second line.
            ("start", f"{launch}\nThe file “private.log” couldn’t be opened: {folder}", launch),
            ("start", f"Could not open {folder}", generic),
            ("start", r"Could not open C:\private file", generic),
            ("start", "ownerUnavailable", "The user must check that BridgeVM is open with this library."),
            ("start", "deadlineExceeded", "The VM may still be starting. Don't start it again now: check bridgevm_status until it is running, "
             "then call bridgevm_wait_guest."),
            ("stop", observed, observed),
            ("stop", gone, gone.replace("check `bridgevm app status`", see)),
            ("stop", "deadlineExceeded", generic),
            ("stop", "stillShuttingDown", "The VM is still running. Let updates finish. If the screen is locked, the user must sign in; "
             "if an app blocks shutdown, save work before closing it. "
             "If Discard changes at shutdown is on, copy important files outside the VM before shutdown. "
             "Another stop can request shutdown again."),
            ("pause", preparing, preparing),
            ("resume", only, only),
            ("suspend", no_3d, no_3d),
            ("suspend", None, generic),
        )
        async with self.client("--vm", self.vm, "--allow", "lifecycle", "--allow", "stop") as client:
            power = next(t for t in (await client.list_tools()).tools if t.name == "bridgevm_power")
            self.assertIn("If Discard changes at shutdown is on, copy important files outside the VM", power.description)
            for command, reason, error in cases:
                with self.subTest(command=command, reason=reason):
                    kind, field = {"start": ("start.v2", "started"), "stop": ("stop.v2", "complete")}.get(
                        command, ("pause.v1", "requested"))
                    report = {"schema": f"bridgevm.app-{kind}", "vmID": self.vm, "libraryPath": folder, field: False,
                              "operation": command, "operationID": "private-operation", "unavailableReason": reason}
                    reply.write_text(json.dumps(report))
                    data = await self.call(client, "power", action=command, error=True)
                    self.assertEqual(data["error"], error)
                    self.assertNotIn("private", json.dumps(data))
                    self.assertNotIn(str(self.fixture.library), json.dumps(data))
        self.assertEqual(len(self.fixture.calls), len(cases))

    async def test_pause_family_lost_replies_are_uncertain_and_not_replayed(self):
        reply = self.refusing_app()
        async with self.client("--vm", self.vm, "--allow", "lifecycle") as client:
            for action, output in [("suspend", json.dumps(dict(operation="suspend", unavailableReason="transportFailure"))),
                                   ("pause", ""), ("resume", '{"requested":')]:
                reply.write_text(output)
                data = await self.call(client, "power", action=action, error=True)
                self.assertIsNone(data["requested"])
                self.assertIn("may still", data["error"])
                self.assertIn("bridgevm_status", data["error"])
            reply.write_text(json.dumps(dict(requested=False, unavailableReason="The VM is already running.")))
            refused = await self.call(client, "power", action="resume", error=True)
            self.assertIs(refused["requested"], False)
            self.assertEqual(refused["error"], "The VM is already running.")
        self.assertEqual([call[1] for call in self.fixture.calls], ["suspend", "pause", "resume", "resume"])

    async def test_installation_status_reports_progress_not_just_a_successful_query(self):
        app = self.fixture.bridgevm
        app.write_text(f"#!{sys.executable}\n" + r'''
import json, sys
from pathlib import Path
assert sys.argv[2] == 'install-status'
with Path(__file__).with_name('calls').open('a') as log:
    print(json.dumps(sys.argv[1:]), file=log)
report = json.loads(Path(__file__).with_name('reply').read_text())
print(json.dumps(report))
sys.exit(0 if report['complete'] else 1)
''')
        async with self.client("--vm", self.vm) as client:
            preparing = dict(phase="preparingSource", canCancel=True, elapsedSeconds=0,
                             sourceActivity="Copying Windows from the ISO… 17%", operationID="private",
                             logTail=["/private/setup.log"])
            app.with_name("reply").write_text(json.dumps(dict(complete=True, observation=preparing)))
            data = await self.call(client, "status", about="installation")
            self.assertEqual(data.get("elapsedSeconds"), 0)
            self.assertEqual(data.get("sourceActivity"), preparing["sourceActivity"])
            self.assertNotIn("private", str(data))
            self.assertFalse(data["complete"])
            for phase, guidance in [("installing", "installation"), ("cancelling", "installation"),
                                    ("cancelled", "BridgeVM"), ("failed", "BridgeVM"), ("done", "readiness")]:
                observation = dict(phase=phase, canCancel=phase == "installing", operationID="private",
                                   logTail=["private setup log"], failure="/private/path")
                app.with_name("reply").write_text(json.dumps(dict(complete=True, observation=observation)))
                data = await self.call(client, "status", about="installation")
                self.assertEqual((data["phase"], data["complete"], data["canCancel"]),
                                 (phase, phase == "done", phase == "installing"))
                self.assertIn(guidance, data["note"])
                self.assertNotIn("private", str(data))
            failure = ("BridgeVM can’t find this VM’s folder. Reconnect its drive or put the whole folder back at this location:\n"
                       "/Volumes/개발 드라이브/odd\tname\nprivate.bundle")
            observation = dict(phase="failed", canCancel=False, failure=failure, logTail=["private setup log"])
            app.with_name("reply").write_text(json.dumps(dict(complete=True, disposition="status", observation=observation)))
            before = len(self.fixture.calls)
            data = await self.call(client, "status", about="installation")
            self.assertEqual(data, dict(ok=True, phase="failed", complete=False, canCancel=False,
                                        note="Reconnect the VM’s drive or put the whole VM folder back in its original location, "
                                             "then choose Check Again in BridgeVM."))
            self.assertEqual(len(self.fixture.calls), before + 1)
            observation["failure"] = ("Windows is installed, but BridgeVM couldn’t confirm the save. "
                                      "Keep the drive connected and check the VM in the library before starting it.")
            app.with_name("reply").write_text(json.dumps(dict(complete=True, observation=observation)))
            data = await self.call(client, "status", about="installation")
            self.assertFalse(data["complete"])
            self.assertIn("readiness", data["note"])
            self.assertNotIn("private", str(data))
            app.with_name("reply").write_text(json.dumps(dict(complete=False, unavailableReason="targetUnavailable")))
            missing = await self.call(client, "status", about="installation", error=True)
            self.assertIn("readiness", missing["error"])
            self.assertNotIn("complete", missing)

    async def test_refused_settings_say_what_to_do(self):
        reply = self.refusing_app()
        cases = (
            (dict(networkEnabled=True), "busy", "Shut down the VM"),
            (dict(networkEnabled=True), "suspended", "Start it and shut it down"),
            (dict(retinaResolution=True), "pendingSetting", "must check this VM’s settings"),
            (dict(startWithBridgeVM=True), "suspended", "change auto-start in BridgeVM"),
            (dict(networkEnabled=True), "ownerUnavailable", "open with this library"),
            (dict(networkEnabled=True), "configurationUnavailable", "bridgevm_list"),
            (dict(networkEnabled=True), "configurationChanged", "Refresh the library"),
            (dict(networkEnabled=True), "mediaUnavailable", "Reconnect"),
            (dict(cpuCount=2, memoryMiB=4096), "saveRefused", "Check disk space"),
            (dict(networkEnabled=True), "Private words", "Read bridgevm_status about settings"),
            (dict(cpuCount=5, memoryMiB=4096), "hostResourceLimit", "up to 4 CPUs and these memory sizes in MiB: 2048, 4096"),
        )
        async with self.client("--vm", self.vm, "--allow", "network", "retina", "auto-start", "resources") as client:
            for args, reason, error in cases:
                with self.subTest(args=args, reason=reason):
                    reply.write_text(json.dumps(dict(vmID=self.vm, complete=False, changed=False, unavailableReason=reason,
                                                     maximumCPUCount=4, memoryChoicesMiB=[2048, 4096])))
                    data = await self.call(client, "change_setting", error=True, **args)
                    self.assertIn(error, data["error"])
                    self.assertNotIn("Private", str(data))
                    if reason == "suspended" and "networkEnabled" in args:
                        self.assertNotIn("auto-start", data["error"])
                        self.assertIn("If Discard changes at shutdown is on, copy important files outside the VM", data["error"])
                    else:
                        self.assertNotIn("Discard changes", data["error"])
        self.assertEqual([call[1] for call in self.fixture.calls], ["set"] * len(cases))

    async def test_lost_setting_reply_suggests_reading_saved_settings_without_replaying(self):
        reply = self.refusing_app()
        async with self.client("--vm", self.vm, "--allow", "resolution") as client:
            for output in ("", '{"complete":'):
                reply.write_text(output)
                result = await self.call(client, "change_setting", guestResolution="1440x900", error=True)
                self.assertIn("may be saved", result["error"])
                self.assertIn("about settings", result["error"])
                self.assertNotIn("changed", result)
        self.assertEqual([call[1] for call in self.fixture.calls], ["set", "set"])

    async def test_disabled_groups_are_named_as_the_users_choice(self):
        async with self.client() as client:
            for expected in ("lifecycle", "input", "exec", "--allow GROUP", "--vm ID", "Only the user", "restart"):
                self.assertIn(expected, client.instructions)
            for name, group in (("power", "lifecycle"), ("pointer", "input screen"), ("windows", "windows"), ("change_setting", "network")):
                refused = await self.call(client, name, vm=self.vm, error=True)
                self.assertIn("Only the user can add --allow", refused["error"])
                self.assertIn(group, refused["error"])
            unknown = await self.call(client, "format_disk", vm=self.vm, error=True)
            self.assertIn("This server has: bridgevm_list", unknown["error"])
            self.assertNotIn("--allow", unknown["error"])
        async with self.client("--vm", self.vm, "--allow", "lifecycle") as client:
            disabled = client.instructions.partition("Not allowed: ")[2].partition(".")[0].split(", ")
            self.assertIn("stop", disabled)
            self.assertNotIn("lifecycle", disabled)
            await self.call(client, "power", action="stop", error=True)
        self.assertEqual(self.fixture.calls, [])

    async def test_an_unavailable_owner_cannot_confirm_that_a_vm_is_stopped(self):
        reply = self.refusing_app()
        async with self.client("--vm", self.vm) as client:
            for saved, guidance in [("present", "open with this library"), ("missing", "bridgevm_list")]:
                reply.write_text(json.dumps(dict(complete=False, sessions=[], suspendStatePresent=True, savedConfiguration=dict(state=saved),
                                                 unavailableReason="ownerUnavailable")))
                data = await self.call(client, "status", error=True)
                self.assertIn(guidance, data["error"])
                self.assertNotIn("state", data)
                self.assertNotIn("guestReady", data)
                self.assertNotIn("suspendStatePresent", data)

    async def test_status_gives_one_answer_without_exposing_process_identity(self):
        process, older = dict(token="private", processID=4242), dict(token="private older", processID=4242)
        exited = dict(process=process, reason="uncaughtSignal", status=15, logPath="private")
        stopped = dict(ownership="owned-exit-observed", connectionState="stopped", acceptedConfigurationDigest="private")
        owned = dict(ownership="owned", connectionState="connected", ownedProcess=process, configurationMatch="same", guestServiceStarted=True)
        off = dict(ok=True, state="not running", guestReady=False)
        up = dict(ok=True, state="running", guestReady=True)
        last = dict(lastExit=dict(reason="uncaughtSignal", status=15))
        cases = (([], off), ([dict(stopped, lastOwnedExit=exited)], off | last),
                 ([dict(stopped, lastOwnedExit=exited, pendingStart=True)], dict(up, state="starting", guestReady=False)),
                 ([dict(owned, lastOwnedExit=exited)], off | last),  # The runner can exit before teardown finishes.
                 ([dict(owned, lastOwnedExit=dict(exited, process=older))], up),
                 ([dict(stopped, lastOwnedExit=exited), owned], up),
                 ([dict(owned, connectionState="booting", guestServiceStarted=False)], dict(up, guestReady=False)),
                 ([dict(owned, connectionState="stopping")], dict(up, state="stopping")),
                 ([dict(owned, paused=True)], dict(up, state="paused", guestReady=False)),
                 ([dict(owned, paused=True, suspending=True)], dict(up, state="suspending", guestReady=False)))
        reply = self.recorded_app()

        async def status(sessions, saved="present", **extra):
            reply.write_text(json.dumps(dict(savedConfiguration=dict(state=saved, digest="private"),
                                             appInstanceID="private", sessions=sessions, **extra)))
            return await self.call(client, "status", vm=self.vm)

        async with self.client() as client:
            self.assertEqual(await status([dict(stopped, lastOwnedExit=exited)], suspendStatePresent=True),
                             dict(off | last, suspendStatePresent=True, note="Saved memory found. Start will try to resume the VM."))
            self.assertEqual(await status([], suspendStatePresent=False), dict(off, suspendStatePresent=False))
            self.assertEqual(await status([owned], suspendStatePresent=True), up)
            self.assertEqual(await status([dict(stopped, pendingStart=True)], suspendStatePresent=True), dict(off, state="starting"))
            self.assertEqual([call[1] for call in self.fixture.calls], ["status"] * 4)
            self.assertIn("bridgevm_list", (await status([], "missing"))["note"])
            for sessions, expected in cases:
                with self.subTest(sessions=sessions):
                    self.assertEqual(await status(sessions), expected)
            disconnected = await status([dict(owned, driveDisconnected=True)])
            self.assertFalse(disconnected["guestReady"])
            self.assertIn("disconnected", disconnected["note"])
            for field in (dict(standardAutomationPaths=False), dict(configurationMatch="different"), dict(ownership="attached-observation")):
                data = await status([owned | field])
                self.assertIn("note", data)
                self.assertNotIn("private", json.dumps(data))

    async def test_status_reports_only_the_connected_windows_runs_guest_tools_id(self):
        reply = self.recorded_app()
        key = "lastReportedGuestToolsID"
        process = dict(token="private", processID=42)
        session = dict(ownership="owned", configurationMatch="same", connectionState="connected",
                       ownedProcess=process, guestServiceStarted=False, lastReportedGuestToolsID="0123456789abcdef")
        ended = dict(session, lastOwnedExit=dict(process=process, reason="exit", status=0))
        async with self.client("--vm", self.vm) as client:
            async def status(*sessions):
                reply.write_text(json.dumps(dict(complete=True, sessions=sessions)))
                return await self.call(client, "status")

            self.assertEqual(await status(session), dict(ok=True, state="running", guestReady=False,
                                                        lastReportedGuestToolsID=session[key]))
            omitted = [(ended,), (session, ended), (dict(session, pendingStart=True),),
                       (dict(session, driveDisconnected=True),), (dict(session, connectionState="booting"),),
                       (dict(session, configurationMatch="different"),), (dict(session, ownership="attached-observation"),),
                       (dict(session, lastReportedGuestToolsID="0123456789ABCDEF"),),
                       (dict(session, lastReportedGuestToolsID="0123456789abcdef private"),)]
            for sessions in omitted:
                self.assertNotIn(key, await status(*sessions))
        self.assertEqual([call[1] for call in self.fixture.calls], ["status"] * (1 + len(omitted)))
        self.assertEqual(self.fixture.commands, [])

    async def test_each_saved_setting_needs_its_own_grant_and_is_sent_once(self):
        # The native CLI echoes what it saved, here with a private field that must not leak.
        reply = self.recorded_app()
        cases = (
            ("network", dict(networkEnabled=False), ["network=off"], ("off", 0, None)),
            ("durability", dict(durableDiskWritesEnabled=True), ["durable-disk-writes=on"], ("on", 1)),
            ("auto-start", dict(startWithBridgeVM=False), ["auto-start=off"], ("off", 0)),
            ("hardware-cursor", dict(hardwareCursor=True), ["hardware-cursor=on"], ("on", 1)),
            ("retina", dict(retinaResolution=True), ["retina=on"], ("on", 1)),
            ("command-key", dict(commandKeyMode="windows"), ["command-key=windows"], ("Mac", "win", True)),
            ("resolution", dict(guestResolution="auto"), ["resolution=auto"], ("AUTO", "1280x720", "")),
            ("resources", dict(cpuCount=2, memoryMiB=4096), ["cpus=2", "memory-mib=4096"], (0, 2.0)),
        )
        tool = "change_setting"
        for group, args, flags, invalid in cases:
            with self.subTest(group=group):
                others = [arg for case in cases if case[0] != group for arg in ("--allow", case[0])]
                async with self.client("--vm", self.vm, *others, "--allow", "input", "--allow", "lifecycle") as client:
                    await self.call(client, tool, error=True, **args)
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
                    self.assertEqual(saved, dict(complete=True, changed=False, ok=True))
                    self.assertEqual([call[3:-3] for call in self.fixture.calls[before:]], [flags])
        self.assertEqual(self.fixture.commands, [])

    async def test_exec_preserves_windows_restart_required_status(self):
        self.fixture.exec_status = 3010
        async with self.client("--vm", self.vm, "--allow", "exec") as client:
            result = await self.call(client, "exec", script="exit 3010", error=True)
            self.assertEqual(result, dict(ok=False, exitCode=1, guestExitCode=3010, output=vmctl_fixture.EXEC_OUTPUT))

    async def test_long_exec_output_keeps_its_start_and_the_error_at_its_end(self):
        self.fixture.exec_status = 100
        self.fixture.exec_output = "Reading package lists\n" + "progress\n" * 4500 + "E: 실패"
        async with self.client("--vm", self.vm, "--allow", "exec") as client:
            result = await self.call(client, "exec", script="build", error=True)
            self.assertEqual((result["exitCode"], result["truncated"]), (100, True))
            lines = result["output"].splitlines()
            self.assertEqual((lines[0], lines[-1]), ("Reading package lists", "E: 실패"))
            self.assertLessEqual(len(result["output"]), 32768)
            start, left_out, end = re.split(r"\n\[… ([0-9]+) characters left out …\]\n", result["output"])
            self.assertEqual(len(start) + int(left_out) + len(end), len(self.fixture.exec_output))
            self.fixture.exec_output = "x" * 32768
            result = await self.call(client, "exec", script="build", error=True)
            self.assertEqual(result["output"], self.fixture.exec_output)
            self.assertNotIn("truncated", result)

    async def test_before_service_start_recommends_the_available_wait_tool(self):
        (self.fixture.library / self.vm / "state").write_text(json.dumps(dict(token="fixture-run", agent=False)))
        async with self.client("--vm", self.vm, "--allow", "exec") as client:
            result = await self.call(client, "exec", script="Get-Date", error=True)
            self.assertEqual(self.fixture.commands, [])
            self.assertIn("bridgevm_wait_guest", result["error"])
            self.assertIn("Nothing was sent", result["error"])
            (self.fixture.library / self.vm / "linux").touch()
            result = await self.call(client, "exec", script="date", error=True)
            self.assertIn("bridgevm_wait_guest", result["error"])
            self.assertIn("qemu-guest-agent", result["error"])
            self.assertEqual(self.fixture.commands, [])

    async def test_keyboard_guidance_distinguishes_digits_shortcuts_and_holds(self):
        async with self.client("--vm", self.vm, "--allow", "input") as client:
            self.assertIn("bridgevm_text", (await self.call(client, "key", key="7", error=True))["error"])
            await self.call(client, "key", vm=self.vm, key="down:ctrl", error=True)
            self.assertEqual(self.fixture.commands, [])
            await self.call(client, "key", vm=self.vm, key="Shift+Ctrl+7")
            typed = await self.call(client, "text", vm=self.vm, text="7")
            self.assertEqual(typed["confirmedCodepoints"], 1)
            self.assertIn("not what the app accepted", typed["note"])
            tool = next(t for t in (await client.list_tools()).tools if t.name == "bridgevm_text")
            self.assertIn("press Enter", tool.description)
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["KEYINPUT", "TEXTINPUT", "TEXTINPUT"])
            self.assertEqual([base64.b64decode(c.split()[2]) for c in self.fixture.commands], [b"ctrl+shift+7", b"7", b"7"])

    async def test_an_app_is_launched_once_by_its_name(self):
        async with self.client("--vm", self.vm, "--allow", "launch") as client:
            await self.call(client, "windows", error=True)
            await self.call(client, "launch_app", vm="other-vm", app=vmctl_fixture.APP_NAME, error=True)
            self.assertEqual(self.fixture.calls, [])
            refused = await self.call(client, "launch_app", app="not listed", error=True)
            self.assertEqual((refused["requested"], refused["apps"]), (False, [vmctl_fixture.APP_NAME]))
            for app in (unicodedata.normalize("NFD", vmctl_fixture.APP_NAME), vmctl_fixture.APP_ID):
                self.assertIs((await self.call(client, "launch_app", app=app))["requested"], True)
        self.assertEqual(sum(c.startswith("STARTAPP ") for c in self.fixture.commands), 2)

    async def test_equivalent_start_menu_names_offer_ids_that_actually_disambiguate(self):
        reply = vmctl_fixture.reply
        other = unicodedata.normalize("NFD", vmctl_fixture.APP_NAME)

        def apps(command):
            label, body = reply(command)
            if command.startswith("STARTAPPS "):
                body += "\n| " + base64.b64encode(other.encode()).decode() + "|" + base64.b64encode(b"Other.App").decode()
            return label, body

        async with self.client("--vm", self.vm, "--allow", "launch") as client:
            with patch.object(vmctl_fixture, "reply", apps):
                choices = await self.call(client, "launch_app", app=vmctl_fixture.APP_NAME, error=True)
                self.assertEqual(choices["apps"], [vmctl_fixture.APP_ID, "Other.App"])
                self.assertFalse(choices["requested"])
                await self.call(client, "launch_app", app=choices["apps"][0])
        self.assertEqual([cmd.split()[0] for cmd in self.fixture.commands], ["STARTAPPS", "STARTAPPS", "STARTAPP"])

    async def test_unconfirmed_linux_copy_names_fallbacks_without_repeating_delivery(self):
        f = self.fixture
        (f.library / f.vm / "linux").touch()
        folder = f.library.parent / "transfer"
        folder.mkdir()
        (folder / "notes.zip").write_bytes(b"notes")
        respond = f.linux
        publications = []

        def lose_publish_reply(command, log):
            if command.startswith("BVQGA exec ") and b"loginctl" in base64.b64decode(command.split()[4]):
                publications.append(command)
                return
            respond(command, log)

        f.linux = lose_publish_reply
        async with self.client("--vm", self.vm, "--files", str(folder), "--allow", "put-file", "--timeout", "2") as client:
            reply = await self.call(client, "put_file", name="notes.zip", error=True)
            for hint in ("may still arrive", "desktop", "home folder", "/var/tmp/bridgevm"):
                self.assertIn(hint, reply["error"])
        self.assertEqual(len(publications), 1)
        self.assertEqual(sum(line.startswith("BVQGA put ") for line in f.commands), 1)

    async def test_transfer_folder_collisions_are_local_refusals(self):
        folder = self.fixture.library.parent / "transfer"
        source = folder / "자료 📝.txt"
        source.mkdir(parents=True)
        (source / "keep").write_bytes(b"original")
        (folder / "link").symlink_to(source)
        async with self.client("--vm", self.vm, "--files", str(folder), "--allow", "put-file", "get-file") as client:
            for name, hint in [(source.name, "ZIP"), ("missing", "no such file"), ("link", "no such file")]:
                reply = await self.call(client, "put_file", name=name, error=True)
                self.assertIn(hint, reply["error"])
            reply = await self.call(client, "get_file", guestPath=rf"C:\out\{source.name}", error=True)
            self.assertIn("file or folder", reply["error"])
        self.assertEqual(self.fixture.calls, [])
        self.assertEqual(self.fixture.commands, [])
        self.assertEqual((source / "keep").read_bytes(), b"original")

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
            self.assertIn("already has a file", again["error"])
        async with self.client("--vm", self.vm, "--files", str(folder), "--allow", "put-file") as client:
            await self.call(client, "get_file", error=True, **get)
            for name in ("../secret.txt", "link.txt", "missing.txt", ".hidden"):
                await self.call(client, "put_file", vm=self.vm, name=name, error=True)
            data = await self.call(client, "put_file", **put)
            self.assertEqual(data["file"], dict(folder="Desktop", name="notes.txt", bytes=12))
        self.assertEqual(self.fixture.received, {"notes.txt": b"from the Mac"})
        (self.fixture.library / self.vm / "linux").touch()
        (folder / "result.txt").unlink()
        async with self.client("--vm", self.vm, "--files", str(folder), "--allow", "put-file") as client:
            data = await self.call(client, "put_file", **put)
            self.assertEqual(data["file"], dict(folder="/home/me/Desktop", name="메모 (2).txt", bytes=12))
            self.assertEqual(self.fixture.received["/var/tmp/bridgevm-put.abcdefghij/file"], b"from the Mac")
        async with self.client("--vm", self.vm, "--files", str(folder), "--allow", "get-file") as client:
            await self.call(client, "get_file", vm=self.vm, guestPath=vmctl_fixture.LINUX_FILE)
        self.assertEqual((folder / "result.txt").read_text(), "from Linux")
        refused = await asyncio.to_thread(subprocess.run, [sys.executable, SERVER, "--vm", "x", "--allow", "put-file"],
                                          capture_output=True, timeout=10)
        self.assertIn(b"--files", refused.stderr)

    async def test_minimized_title_match_does_not_read_another_apps_controls(self):
        self.fixture.window_flags = "min=1"
        self.fixture.other_windows = ["7 9 0 0 800 600 T3RoZXI= fg=1"]  # Other
        async with self.client("--vm", self.vm, "--allow", "windows") as client:
            seen = await self.call(client, "windows", waitForTitle="문서")
            self.assertEqual(len(seen["windows"]), 2)
            self.assertIn("minimized", seen["stateError"])
            self.assertNotIn("controlsWindow", seen)
            self.assertNotIn("controls", seen)
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["WINLIST"])
            explicit = await self.call(client, "windows", waitForTitle="문서", window="7:9")
            self.assertEqual(explicit["controlsWindow"], "7:9")

    async def test_windows_can_wait_for_a_title(self):
        async with self.client("--vm", self.vm, "--allow", "windows") as client:
            seen = await self.call(client, "windows", vm=self.vm, waitForTitle=unicodedata.normalize("NFD", "문서"))
            self.assertEqual(seen["controlsWindow"], "123:456")
            self.assertEqual(seen["windows"][0]["title"], "문서 🙂")
            closed = await self.call(client, "windows", vm=self.vm, error=True, waitForClosed="123:456")
            self.assertIn("still open", closed["error"])
            self.assertEqual(closed["windows"][0]["title"], "문서 🙂")
            await self.call(client, "windows", vm=self.vm, error=True, waitForTitle="문서", waitForClosed="123:456")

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
            self.assertIn("custom paths", (await self.call(client, "status", vm=self.vm))["note"])
            state.write_text(json.dumps(dict(original, standardAutomationPaths=True)))
            await self.call(client, "screenshot", vm=self.vm)
            state.write_text(json.dumps(original))  # Legacy owner: status unknown, existing commands unchanged.
            self.assertNotIn("note", await self.call(client, "status", vm=self.vm))
            await self.call(client, "screenshot", vm=self.vm)

    async def test_second_display_is_view_only_and_replaces_the_previous_pointer_frame(self):
        logs = self.fixture.library / self.vm / "logs/hvf"
        second = logs / "display2.fb"
        image = bytearray((logs / "display.fb").read_bytes())
        second.write_bytes(image)
        async with self.client("--vm", self.vm, "--allow", "screen", "input") as client:
            first = await self.call(client, "screenshot")
            shot = await self.call(client, "screenshot", display=2, crop=dict(x=0, y=0, width=1, height=1))
            self.assertEqual((shot["display"], shot["width"]), (2, 1))
            for frame in (first, shot):
                denied = await self.call(client, "pointer", action="click", x=0, y=0, frameId=frame["frameId"], error=True)
                self.assertIn("one active display", denied["error"])
            image[24], image[64] = 6, 20
            second.write_bytes(image)
            changed = await self.call(client, "screenshot", changedSince=shot["frameId"])
            self.assertEqual(changed["display"], 2)
            self.assertEqual(self.fixture.commands, [])

    async def test_second_display_window_needs_window_access_and_is_view_only(self):
        logs = self.fixture.library / self.vm / "logs/hvf"
        (logs / "display2.fb").write_bytes((logs / "display.fb").read_bytes())
        self.fixture.window = "123 456 3 0 1 1"
        self.fixture.window_flags = "fg=1 d2=2,0,2,1"
        args = dict(window="123:456", display=2)
        async with self.client("--vm", self.vm, "--allow", "screen") as client:
            await self.call(client, "screenshot", error=True, **args)
            self.assertEqual(self.fixture.commands, [])
        async with self.client("--vm", self.vm, "--allow", "screen", "windows", "input") as client:
            shot = await self.call(client, "screenshot", **args)
            self.assertEqual((shot["display"], shot["cropX"], shot["width"]), (2, 1, 1))
            await self.call(client, "pointer", error=True, action="click", x=0, y=0, frameId=shot["frameId"])
            self.assertEqual([c.split()[0] for c in self.fixture.commands], ["WINLIST", "WINLIST"])

    async def test_primary_click_needs_one_active_windows_display_and_a_new_frame(self):
        self.fixture.active_displays = 2
        async with self.client("--vm", self.vm, "--allow", "screen", "input") as client:
            shot = await self.call(client, "screenshot")
            click = dict(action="click", x=0, y=0, frameId=shot["frameId"])
            denied = await self.call(client, "pointer", error=True, **click)
            self.assertIn("Nothing was sent", denied["error"])
            self.assertIn("one active display", denied["error"])
            self.assertIn("new screenshot", denied["error"])
            self.assertEqual(len(self.fixture.commands), 1)
            self.assertEqual(base64.b64decode(self.fixture.commands[0].split()[2]), b"click:2x1/8192x16384")
            self.fixture.active_displays = 1
            spent = await self.call(client, "pointer", error=True, **click)
            self.assertIn("new screenshot", spent["error"])
            self.assertEqual(len(self.fixture.commands), 1)
            click["frameId"] = (await self.call(client, "screenshot"))["frameId"]
            await self.call(client, "pointer", **click)
            self.assertEqual(len(self.fixture.commands), 2)

    async def test_screen_only_wait_checks_visible_crop_and_never_grants_input(self):
        async with self.client("--vm", self.vm, "--allow", "screen") as client:
            initial = await self.call(client, "screenshot", vm=self.vm, crop=dict(x=1, y=0, width=1, height=1))
            self.assertEqual(set(initial), {"ok", "frameId", "width", "height", "cropX", "cropY"})
            args = dict(vm=self.vm, changedSince=initial["frameId"])
            await self.call(client, "screenshot", error=True, crop=dict(x=0, y=0, width=1, height=1), **args)
            display = self.fixture.library / self.vm / "logs/hvf/display.fb"
            pixels = bytearray(display.read_bytes())
            pixels[24], pixels[-4] = 4, 0
            display.write_bytes(pixels)  # An app may already have painted before the wait starts.
            changed = await self.call(client, "screenshot", **args)
            self.assertEqual((changed["width"], changed["cropX"]), (1, 1))
            self.assertNotEqual(changed["frameId"], initial["frameId"])
            await self.call(client, "screenshot", error=True, **args)
            self.assertEqual(self.fixture.commands, [])

    async def test_resize_retires_pointer_and_change_refs_before_new_pixels_arrive(self):
        logs = self.fixture.library / self.vm / "logs/hvf"
        async with self.client("--vm", self.vm, "--allow", "screen", "input") as client:
            for width, outcome in [(400, "rejected"), (600, "uncertain"), (800, "accepted")]:
                frame = await self.call(client, "screenshot")
                move = dict(action="scroll", frameId=frame["frameId"], x=0, y=0, ticks=1)
                pending = asyncio.create_task(self.call(client, "resize", width=width, height=600, error=outcome != "accepted"))
                async with asyncio.timeout(4):
                    while f"RESIZE {width}x600" not in self.fixture.live:
                        await asyncio.sleep(.02)
                await self.call(client, "screenshot", error=True)  # Must not overtake the resize.
                with (logs / "run.log").open("a") as log:
                    if outcome == "rejected":
                        print(f"live input rejected: kind=resize {width}x600 (no-gpu/out-of-range)", file=log)
                    else:
                        print(f"BVAGENT CMD DISPLAYMODE {width} 600 exit=0", file=log)
                        if outcome == "accepted":
                            print(f"| BVDISPLAY target={width}x600 after={width}x600 result=0", file=log)
                        print(f"BVAGENT END DISPLAYMODE {width} 600", file=log)
                await pending
                await self.call(client, "pointer", error=outcome != "rejected", **move)
                if outcome != "rejected":
                    stale = await self.call(client, "screenshot", changedSince=frame["frameId"], error=True)
                    self.assertIn("new screenshot", stale["error"])
            self.assertEqual(len(self.fixture.commands), 1)
            (logs / "display.fb").write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 800, 600, 3200, 0x34325258, 4) + bytes(1920000))
            fresh = await self.call(client, "screenshot")
            await self.call(client, "pointer", **dict(move, frameId=fresh["frameId"]))
            self.assertEqual(len(self.fixture.commands), 2)

    async def test_same_size_resize_keeps_change_baseline_after_scroll(self):
        logs = self.fixture.library / self.vm / "logs/hvf"
        display = logs / "display.fb"
        pixels = bytearray(struct.pack("<6IQ32x", 0x42564642, 1, 200, 100, 800, 0x34325258, 2) + bytes(80000))
        display.write_bytes(pixels)
        async with self.client("--vm", self.vm, "--allow", "screen", "input") as client:
            shot = await self.call(client, "screenshot", crop=dict(x=0, y=0, width=1, height=1))
            scroll = dict(action="scroll", frameId=shot["frameId"], x=0, y=0, ticks=1)
            await self.call(client, "pointer", **scroll)
            pending = asyncio.create_task(self.call(client, "resize", width=200, height=100))
            async with asyncio.timeout(4):
                while "RESIZE 200x100" not in self.fixture.live:
                    await asyncio.sleep(.02)
            with (logs / "run.log").open("a") as log:
                print("BVAGENT CMD DISPLAYMODE 200 100 exit=0\n| BVDISPLAY target=200x100 after=200x100 result=0\n"
                      "BVAGENT END DISPLAYMODE 200 100", file=log)
            await pending
            await self.call(client, "pointer", error=True, **scroll)
            unchanged = await self.call(client, "screenshot", changedSince=shot["frameId"], error=True)
            self.assertIs(unchanged["changed"], False)
            pixels[24], pixels[64] = 4, 42
            display.write_bytes(pixels)
            changed = await self.call(client, "screenshot", changedSince=shot["frameId"])
            self.assertEqual(changed["width"], 1)
            self.assertEqual(len(self.fixture.commands), 1)

    async def test_resize_invalidates_the_crop_even_if_the_old_size_returns(self):
        async with self.client("--vm", self.vm, "--allow", "screen") as client:
            crop = dict(x=0, y=0, width=1, height=1)
            first = await self.call(client, "screenshot", crop=crop)
            display = self.fixture.library / self.vm / "logs/hvf/display.fb"
            original = bytearray(display.read_bytes())
            display.write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 3, 1, 12, 0x34325258, 4) + bytes(12))
            old = dict(changedSince=first["frameId"])
            resized = await self.call(client, "screenshot", error=True, **old)
            self.assertIn("size changed", resized["error"])
            original[24], original[64] = 6, 42
            display.write_bytes(original)
            stale = await self.call(client, "screenshot", error=True, **old)
            self.assertIn("new screenshot", stale["error"])
            fresh = await self.call(client, "screenshot", crop=crop)
            original[24], original[64] = 8, 43
            display.write_bytes(original)
            await self.call(client, "screenshot", changedSince=fresh["frameId"])
            self.assertEqual(self.fixture.commands, [])

    async def test_app_relaunch_invalidates_a_frame_without_claiming_the_vm_restarted(self):
        async with self.client("--vm", self.vm, "--allow", "screen") as client:
            frame = await self.call(client, "screenshot")
            state = self.fixture.library / self.vm / "state"
            state.write_text(json.dumps(dict(json.loads(state.read_text()), appInstanceID="new-app")))
            stale = await self.call(client, "screenshot", changedSince=frame["frameId"], error=True)
            self.assertIn("BridgeVM", stale["error"])
            self.assertIn("new screenshot", stale["error"])
            self.assertEqual((await self.call(client, "status"))["state"], "running")
            await self.call(client, "screenshot")
            self.assertEqual(self.fixture.commands, [])

    async def test_changed_image_does_not_grant_or_preserve_pixel_input(self):
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input") as client:
            first = await self.call(client, "screenshot", vm=self.vm)
            display = self.fixture.library / self.vm / "logs/hvf/display.fb"
            pixels = bytearray(display.read_bytes())
            pixels[24], pixels[-4] = 4, 0
            display.write_bytes(pixels)
            changed = await self.call(client, "screenshot", vm=self.vm, changedSince=first["frameId"])
            for key in (first["frameId"], changed["frameId"]):
                await self.call(client, "pointer", vm=self.vm, frameId=key, action="click", x=0, y=0, error=True)
            self.assertEqual(self.fixture.commands, [])

    async def test_windows_come_with_the_controls_of_one_in_the_read_only_guest_lane(self):
        self.fixture.window = "123 456 20 10 800 600"
        async with self.client("--vm", self.vm, "--allow", "windows") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(set(tools), {"bridgevm_list", "bridgevm_status", "bridgevm_wait_guest", "bridgevm_windows"})
            self.assertTrue(tools["bridgevm_windows"].annotations.read_only_hint)
            for bad in (dict(vm="other-vm"), dict(window="0:1"), dict(window="123"), dict(action="click")):
                await self.call(client, "windows", error=True, **bad)
            self.assertEqual(self.fixture.calls, [])
            self.hold_inspect()
            root = self.fixture.bridgevm.parent
            pending = asyncio.create_task(self.call(client, "windows"))
            try:
                async with asyncio.timeout(5):
                    while not (root / "held").exists():
                        await asyncio.sleep(.02)
                self.assertIn("Nothing was sent", (await self.call(client, "windows", error=True))["error"])
                await self.call(client, "status")
                self.assertEqual(self.fixture.commands, [])
            finally:
                (root / "release").touch()
                data = await pending
            self.assertEqual(data, dict(
                ok=True, windows=[dict(window="123:456", title="문서 🙂", at=[20, 10, 800, 600], foreground=True)],
                controlsWindow="123:456", controls=[
                    dict(type="button", name="칠 🙂", id="num7Button", at=[20, 10, 60, 40]),
                    dict(type="edit", name="", password=True, at=[20, 60, 200, 24]),
                    dict(type="document", name="", value="칠 🙂", disabled=True, at=[20, 90, 200, 24])]))
            await self.call(client, "windows", window="77:8")
            self.assertEqual(self.fixture.commands[-1].split()[-3:], ["list", "77", "8"])
            with patch.object(vmctl_fixture, "reply", lambda c: (c, "private diagnostic")):
                partly = await self.call(client, "windows")
            self.assertIn("stateError", partly)
            self.assertNotIn("private", json.dumps(partly))

    async def test_press_control_has_its_own_permission_and_is_never_repeated(self):
        press = dict(vm=self.vm, window="123:456", type="button", name="칠 🙂", returnState=False)
        async with self.client("--vm", self.vm, "--allow", "windows", "--allow", "input") as client:
            await self.call(client, "press_control", error=True, **press)
        async with self.client("--vm", self.vm, "--allow", "press-control", "screen", "input") as client:
            tool, = [t for t in (await client.list_tools()).tools if t.name == "bridgevm_press_control"]
            self.assertTrue(tool.annotations.destructive_hint)
            for bad in (dict(vm="other-vm"), dict(type="button x"), dict(id=""), dict(times=2)):
                await self.call(client, "press_control", error=True, **dict(press, **bad))
            self.assertEqual(self.fixture.commands, [])
            frame = (await self.call(client, "screenshot", vm=self.vm))["frameId"]
            self.assertIs((await self.call(client, "press_control", id="num7Button", **press))["requested"], True)
            stale = await self.call(client, "pointer", vm=self.vm, frameId=frame, action="click", x=0, y=0, error=True)
            self.assertIn("new screenshot", stale["error"])  # The press may have changed what is there.
            self.assertIs((await self.call(client, "press_control", error=True, **dict(press, name="--help")))["requested"], False)
            with patch.object(vmctl_fixture, "reply", lambda c: (c, "SENT invoke")):
                self.assertIsNone((await self.call(client, "press_control", error=True, **press))["requested"])
            self.assertEqual(len(self.fixture.commands), 3)

    async def test_set_field_needs_input_and_can_return_the_state_afterwards(self):
        field = dict(vm=self.vm, window="123:456", type="edit", name="이름")
        grants = ("--vm", self.vm, "--allow", "windows")
        async with self.client(*grants, "--allow", "press-control") as client:
            await self.call(client, "set_field", error=True, text="x", **field)
            data = await self.call(client, "windows")
            self.assertEqual((len(data["windows"]), len(data["controls"])), (1, 3))
        self.fixture.commands.clear()
        async with self.client(*grants, "--allow", "input") as client:
            await self.call(client, "set_field", error=True, text="x", **dict(field, type="button"))
            data = await self.call(client, "set_field", text="--값", **field)
            self.assertEqual((data["requested"], len(data["controls"])), (True, 3))
        self.assertEqual(base64.b64decode(self.fixture.commands[0].split()[-1]).decode(), "--값")
        self.assertEqual(len(self.fixture.commands), 3)

    async def test_linux_sleep_stops_text_and_spends_wake_frames(self):
        f = self.fixture
        bundle = f.library / f.vm
        (bundle / "linux").touch()
        f.sleep_after_key = True
        async with self.client("--vm", self.vm, "--allow", "screen", "input") as client:
            image = await self.call(client, "screenshot")
            partial = await self.call(client, "text", text="x" * 32 + "tail", error=True)
            # Linux went to sleep before the first acceptance: that batch may have only woken it.
            self.assertEqual(partial["confirmedCodepoints"], 0)
            self.assertIn("asleep", partial["error"])
            stale = await self.call(client, "pointer", frameId=image["frameId"], action="click", x=0, y=0, error=True)
            self.assertIn("new screenshot", stale["error"])
            self.assertEqual(f.live, ["KEY text-hex:" + "78" * 32])
            status = await self.call(client, "status")
            self.assertTrue(status["guestAsleep"])
            self.assertFalse(status["guestReady"])
            self.assertIn("wake", status["note"])
            self.assertIn("asleep", (await self.call(client, "wait_guest", error=True))["error"])
            f.sleep_after_key = False
            for tool in ("key", "pointer"):
                image = await self.call(client, "screenshot")
                click = dict(frameId=image["frameId"], action="click", x=0, y=0)
                wake = await self.call(client, tool, **(dict(key="space") if tool == "key" else click))
                self.assertTrue(wake["wakeAttempted"])
                self.assertIn("already awake", wake["output"])
                self.assertNotIn("confirmedCodepoints", wake)
                stale = await self.call(client, "pointer", error=True, **click)
                self.assertIn("new screenshot", stale["error"])
            display = bundle / "logs/hvf/display.fb"
            pixels = bytearray(display.read_bytes())
            pixels[24], pixels[64] = 4, 42
            display.write_bytes(pixels)
            await self.call(client, "screenshot", changedSince=image["frameId"])
            self.assertEqual(f.live[1:], ["KEY space", "POINTER click:8192x16384"])
            f.reject_click = True
            image = await self.call(client, "screenshot")
            failure = await self.call(client, "pointer", frameId=image["frameId"], action="click", x=0, y=0, error=True)
            self.assertTrue(failure["wakeAttempted"])
            f.reject_click = False
            old = await self.call(client, "screenshot")
            with (bundle / "logs/hvf/run.log").open("a") as log:
                print("BVSLEEP awake", file=log)
            (bundle / "state").write_text(json.dumps(dict(token="fixture-run")))
            stale = await self.call(client, "pointer", frameId=old["frameId"], action="click", x=0, y=0, error=True)
            self.assertIn("new screenshot", stale["error"])
            self.assertEqual(len(f.live), 4)
            # The status and log cursor can both miss the sleep transition. The VMM knows what it did.
            f.sleep_receipt = True
            dropped = await self.call(client, "text", text="z", error=True)
            self.assertEqual(dropped["confirmedCodepoints"], 0)
            self.assertTrue(dropped["wakeAttempted"])
            self.assertEqual(f.commands, [])

    async def test_a_linux_vm_uses_the_same_input_and_screen_tools(self):
        (self.fixture.library / self.vm / "linux").touch()
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input", "--allow", "windows") as client:
            self.assertEqual((await self.call(client, "list"))["vms"][0]["guestOS"], "linux")
            frame = await self.call(client, "screenshot", vm=self.vm)
            await self.call(client, "pointer", vm=self.vm, frameId=frame["frameId"], action="click", x=1, y=0)
            await self.call(client, "pointer", vm=self.vm, frameId=frame["frameId"], action="move", x=0, y=0, error=True)
            typed = await self.call(client, "text", vm=self.vm, text="ls\n")
            self.assertNotIn("note", typed)
            self.assertIn("Linux doesn't confirm input", typed["output"])
            self.assertIn("Guest Tools", (await self.call(client, "windows", vm=self.vm, error=True))["error"])
        self.assertEqual(self.fixture.live, ["POINTER click:24576x16384", "KEY text-hex:6c73", "KEY enter"])

    async def test_focus_requires_both_permissions_and_a_fresh_foreground_observation(self):
        target = dict(vm=self.vm, window="123:456")
        for group in ("windows", "input"):
            async with self.client("--vm", self.vm, "--allow", group) as client:
                self.assertNotIn("bridgevm_focus_window", [t.name for t in (await client.list_tools()).tools])
        async with self.client("--vm", self.vm, "--allow", "windows", "screen", "input") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertFalse(tools["bridgevm_focus_window"].annotations.destructive_hint)
            await self.call(client, "focus_window", error=True, **dict(target, window="123:457"))
            same = await self.call(client, "focus_window", **target)
            self.assertIs(same["requested"], False)
            frame = await self.call(client, "screenshot", vm=self.vm)
            self.fixture.window_flags = "min=1"
            switched = await self.call(client, "focus_window", **target)
            stale = await self.call(client, "pointer", vm=self.vm, frameId=frame["frameId"],
                                    action="click", x=0, y=0, error=True)
            self.assertIn("new screenshot", stale["error"])
            self.assertTrue(switched["requested"])
            self.assertNotIn("title", switched)
            self.fixture.window_flags = ""
            self.fixture.focus_outcome = "unchanged"
            await self.call(client, "focus_window", error=True, **target)
            self.fixture.focus_outcome = "refused"
            denied = await self.call(client, "focus_window", error=True, **target)
            self.assertIs(denied["requested"], False)
            self.assertIn("another window in front", denied["error"])
            self.fixture.focus_outcome = "restart"
            unknown = await self.call(client, "focus_window", error=True, **target)
            self.assertIsNone(unknown["requested"])
            requests = [c for c in self.fixture.commands if not c.startswith("WINLIST ")]
            self.assertEqual(len(requests), 5)
            for command in requests:
                self.assertRegex(command, r"^WINRESTORE focus:123:45[67]:[a-f0-9-]{36}$")

    async def test_window_crop_checks_the_foreground_before_capture_and_pixel_input(self):
        target = "123:456"
        async with self.client("--vm", self.vm, "--allow", "screen") as client:
            await self.call(client, "screenshot", vm=self.vm, window=target, error=True)
            self.assertEqual(self.fixture.calls, [])
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "windows", "--allow", "input") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertNotIn("bridgevm_exec", tools)
            self.assertIn("window", tools["bridgevm_screenshot"].input_schema["properties"])
            self.fixture.window = "123 456 1 0 1 1"
            await self.call(client, "screenshot", vm=self.vm, window=target, crop=dict(x=0, y=0, width=1, height=1), error=True)
            self.assertEqual(self.fixture.commands, [])
            capture = await self.call(client, "screenshot", vm=self.vm, window=target)
            self.assertEqual((capture["cropX"], capture["width"]), (1, 1))
            click = dict(vm=self.vm, frameId=capture["frameId"], action="click", x=0, y=0)
            await self.call(client, "pointer", **click)
            self.assertEqual(base64.b64decode(self.fixture.commands[-1].split()[2]), b"click:2x1/24576x16384@123:456:1,0,1,1")
            click["frameId"] = (await self.call(client, "screenshot", vm=self.vm, window=target))["frameId"]
            self.fixture.window = "123 456 0 0 1 1"  # The same window moved.
            denied = await self.call(client, "pointer", error=True, **click)
            self.assertIn("window", denied["error"])
            self.assertEqual(sum(c.startswith("POINTERINPUT ") for c in self.fixture.commands), 2)
            self.assertIn("new screenshot", (await self.call(client, "pointer", error=True, **click))["error"])

    async def test_scroll_checks_the_window_before_dispatching_once(self):
        self.fixture.active_displays = 2  # Scroll has no Guest Tools frame guard.
        async with self.client("--vm", self.vm, "--allow", "windows", "input", "screen") as client:
            async def target():
                frame = await self.call(client, "screenshot", window="123:456")
                return dict(frameId=frame["frameId"], action="scroll", ticks=1, x=0, y=0)

            self.fixture.window = "123 456 1 0 1 1"
            stale = await target()
            self.fixture.window = "123 456 0 0 1 1"
            moved = await self.call(client, "pointer", error=True, **stale)
            self.assertIn("window moved", moved["error"])
            background = await target()
            self.fixture.window_flags = ""
            await self.call(client, "pointer", error=True, **background)
            self.assertFalse(any(cmd.startswith("POINTERINPUT ") for cmd in self.fixture.commands))
            self.fixture.window_flags = "fg=1"
            await self.call(client, "pointer", **await target())
            sent = [cmd for cmd in self.fixture.commands if cmd.startswith("POINTERINPUT ")]
            self.assertEqual([base64.b64decode(cmd.split()[2]) for cmd in sent], [b"scroll:1@8192x16384"])

    async def test_button_center_is_relative_to_the_captured_window(self):
        self.fixture.window = "123 456 20 10 800 600"
        display = self.fixture.library / self.vm / "logs/hvf/display.fb"
        header = struct.pack("<6IQ32x", 0x42564642, 1, 1024, 768, 4096, 0x34325258, 4)
        display.write_bytes(header + bytes(4096 * 768))
        async with self.client("--vm", self.vm, "--allow", "windows",
                               "--allow", "screen", "--allow", "input") as client:
            target = "123:456"
            info = await self.call(client, "windows", window=target)
            button, = [b for b in info["controls"] if b.get("id") == "num7Button"]
            meta = (await self.call(client, "screenshot", vm=self.vm, window=target))
            x, y, width, height = button["at"]
            x, y = x + width // 2 - meta["cropX"], y + height // 2 - meta["cropY"]
            self.assertEqual((x, y), (30, 20))
            await self.call(client, "pointer", vm=self.vm, frameId=meta["frameId"], action="click", x=x, y=y)
            self.assertEqual(base64.b64decode(self.fixture.commands[-1].split()[2]),
                             b"click:1024x768/1616x1301@123:456:20,10,800,600")

    async def test_drag_uses_two_pixels_of_the_latest_image_once(self):
        tool = "pointer"
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "windows", "--allow", "input") as client:
            async def target(**region):
                shot = await self.call(client, "screenshot", vm=self.vm, **region)
                return dict(vm=self.vm, frameId=shot["frameId"], action="drag", x=0, y=0, toX=1, toY=0)

            sent = lambda: [base64.b64decode(c.split()[2]) for c in self.fixture.commands if c.startswith("POINTERINPUT ")]
            drag = await target()
            for bad in (dict(toX=2), dict(toY=1), dict(x=2), dict(toX=0), dict(toX=1.0), dict(frameId="0" * 32), dict(action="click"), dict(ticks=1)):
                await self.call(client, tool, error=True, **dict(drag, **bad))
            self.assertEqual(self.fixture.commands, [])
            self.assertEqual((await self.call(client, tool, **drag))["insertedEvents"], 14)
            self.assertEqual(sent(), [b"drag:2x1/8192x16384,24576x16384"])
            # What was under both pixels may have moved, so even a confirmed drag spends the image.
            await self.call(client, tool, error=True, **drag)
            await self.call(client, "pointer", error=True, vm=self.vm, frameId=drag["frameId"], action="click", x=0, y=0)
            display = self.fixture.library / self.vm / "logs/hvf/display.fb"
            display.write_bytes(struct.pack("<6IQ32x", 0x42564642, 1, 4, 1, 16, 0x34325258, 4) + bytes(16))
            self.fixture.window = "123 456 1 0 3 1"
            drag = await target(window="123:456")
            await self.call(client, tool, **dict(drag, x=1, toX=2))
            self.assertEqual(sent()[-1], b"drag:4x1/20480x16384,28672x16384@123:456:1,0,3,1")
            drag = await target()
            with patch.object(vmctl_fixture, "reply", lambda command: (" ".join(command.split()[:2]), "no receipt")):
                uncertain = await self.call(client, tool, error=True, **drag)
            self.assertIn("not replayed", uncertain["error"])
            await self.call(client, tool, error=True, **drag)
            self.assertEqual(len(sent()), 3)
            scroll = await target()
            for key in ("toX", "toY"):
                del scroll[key]
            scroll["action"] = "scroll"
            await self.call(client, tool, error=True, **scroll)
            await self.call(client, tool, ticks=-3, **scroll)
            self.assertEqual(sent()[-1], b"scroll:-3@4096x16384")
            await self.call(client, tool, error=True, ticks=-3, **scroll)

    async def test_pixel_input_is_relative_to_latest_image_and_bound_to_its_run(self):
        for group in ("screen", "input"):
            async with self.client("--vm", self.vm, "--allow", group) as client:
                self.assertNotIn("bridgevm_pointer_pixel", [t.name for t in (await client.list_tools()).tools])
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input") as client:
            first = await self.call(client, "screenshot", vm=self.vm)
            tile = await self.call(client, "screenshot", vm=self.vm, crop=dict(x=1, y=0, width=1, height=1))
            self.assertNotIn("fixture-run", json.dumps(tile))
            click = dict(vm=self.vm, frameId=tile["frameId"], action="click", x=0, y=0)
            await self.call(client, "pointer", error=True, **dict(click, frameId=first["frameId"]))
            await self.call(client, "pointer", error=True, **dict(click, x=1))
            self.assertEqual(self.fixture.commands, [])
            await self.call(client, "pointer", **click)
            payload = self.fixture.commands[0].split()[2]
            self.assertEqual(base64.b64decode(payload), b"click:2x1/24576x16384")
            # Even a successful click can change what lies under these pixels.
            spent = await self.call(client, "pointer", error=True, **click)
            self.assertIn("new screenshot", spent["error"])
            self.assertEqual(len(self.fixture.commands), 1)
            click["frameId"] = (await self.call(client, "screenshot", vm=self.vm))["frameId"]
            (self.fixture.library / self.vm / "state").write_text(json.dumps({"token": "new-run"}))
            refused = await self.call(client, "pointer", error=True, **click)
            self.assertIn("started again", refused["error"])
            log_path = self.fixture.library / self.vm / "logs/hvf/run.log"
            with log_path.open("a") as log:
                log.write("BVAGENT re-")
            fresh = await self.call(client, "screenshot", vm=self.vm)
            click["frameId"] = fresh["frameId"]
            with log_path.open("a") as log:
                print("READY BRIDGEVM", file=log)
            refused = await self.call(client, "pointer", error=True, **click)
            self.assertIn("restarted", refused["error"])
            self.assertEqual(len(self.fixture.commands), 1)
            fresh = await self.call(client, "screenshot", vm=self.vm)
            click["frameId"] = fresh["frameId"]
            reply = vmctl_fixture.reply
            with patch.object(vmctl_fixture, "reply", lambda command: (reply(command)[0], "no receipt")):
                await self.call(client, "pointer", error=True, **click)
            again = await self.call(client, "pointer", error=True, **click)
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
                await self.call(client, "pointer", vm=self.vm, error=True, action="click",
                                frameId=first["frameId"], x=0, y=0)
                # A key can wake Linux before the in-flight screenshot becomes actionable.
                (self.fixture.library / self.vm / "linux").touch()
                (self.fixture.library / self.vm / "state").write_text(json.dumps(dict(token="fixture-run", asleep=True)))
                await self.call(client, "key", vm=self.vm, error=True, key="shift")
                self.assertEqual(self.fixture.live, [])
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
        target = "123:456"
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "windows") as client:
            pending = asyncio.create_task(self.call(client, "screenshot", vm=self.vm, window=target))
            try:
                async with asyncio.timeout(5):
                    while not (root / "held").exists():
                        await asyncio.sleep(.02)
                await self.call(client, "windows", vm=self.vm, error=True)
                await self.call(client, "screenshot", vm=self.vm, window=target, error=True)
                await self.call(client, "status", vm=self.vm)
                self.assertEqual(self.fixture.commands, [])
            finally:
                (root / "release").touch()
                await pending

    async def test_restart_after_pixel_dispatch_cannot_confirm_insertion(self):
        async with self.client("--vm", self.vm, "--allow", "screen", "--allow", "input") as client:
            capture = await self.call(client, "screenshot", vm=self.vm)
            click = dict(vm=self.vm, frameId=capture["frameId"], action="click", x=0, y=0)
            original = vmctl_fixture.reply

            def restart(command):
                with (self.fixture.library / self.vm / "logs/hvf/run.log").open("a") as log:
                    print("BVAGENT re-READY guest", file=log)
                return original(command)

            with patch.object(vmctl_fixture, "reply", restart):
                result = await self.call(client, "pointer", error=True, **click)
            self.assertIn("restarted", result["error"])
            await self.call(client, "pointer", error=True, **click)
            self.assertEqual(len(self.fixture.commands), 1)

    async def test_verify_only_checks_the_requested_id_and_never_exposes_paths_or_creation(self):
        reply = self.recorded_app()
        snapshot = "20261226-120002.snapshot"
        async with self.client("--vm", self.vm, "--allow", "snapshot-verify") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertTrue(tools["bridgevm_snapshot_verify"].annotations.read_only_hint)
            self.assertNotIn("bridgevm_snapshot_create", tools)
            await self.call(client, "snapshot_create", error=True)
            for bad in ("Before update", "../" + snapshot, "--help", snapshot + "\n"):
                await self.call(client, "snapshot_verify", snapshotId=bad, error=True)
            await self.call(client, "snapshot_verify", vm="other", snapshotId=snapshot, error=True)
            self.assertEqual(self.fixture.calls, [])
            report = dict(command="verify", complete=True, snapshotID=snapshot, snapshotPath="/private/user",
                          detail="private helper log", warning="private label")
            reply.write_text(json.dumps(report))
            data = await self.call(client, "snapshot_verify", snapshotId=snapshot)
            self.assertEqual(data["snapshotId"], snapshot)
            self.assertEqual(data["checked"], ["systemDisk", "uefiVariables"])
            self.assertNotIn("private", str(data))
            reply.write_text(json.dumps(report | dict(memoryChecked=True)))
            data = await self.call(client, "snapshot_verify", snapshotId=snapshot)
            self.assertEqual(data["checked"], ["systemDisk", "uefiVariables", "savedMemory", "deviceState"])
            self.assertNotIn("private", str(data))
            for bad in (dict(complete=False), dict(snapshotID="20261226-120003.snapshot"), dict(command="create")):
                reply.write_text(json.dumps(report | bad))
                data = await self.call(client, "snapshot_verify", snapshotId=snapshot, error=True)
                self.assertNotIn("private", str(data))
                self.assertNotIn("snapshotId", data)
            self.assertEqual([args[1:-3] for args in self.fixture.calls], [["snapshot-verify", self.vm, "--snapshot", snapshot]] * 5)

    async def test_snapshot_create_returns_only_the_confirmed_id_without_listing(self):
        reply = self.recorded_app()
        snapshot = "20261226-120002.snapshot"
        folder = "/private/개발 VM/metadata/snapshots/"
        async with self.client("--vm", self.vm, "--allow", "snapshot") as client:
            for path in [folder + snapshot, None, folder + "private.snapshot", folder + "20260230-120002.snapshot"]:
                report = dict(complete=True, command="create", libraryPath="/private", name="private label")
                if path is not None:
                    report["snapshotPath"] = path
                reply.write_text(json.dumps(report))
                data = await self.call(client, "snapshot_create")
                expected = dict(ok=True, complete=True)
                if path == folder + snapshot:
                    expected["snapshotId"] = snapshot
                self.assertEqual(data, expected)
        self.assertEqual([args[1] for args in self.fixture.calls], ["snapshot-create"] * 4)

    async def test_named_snapshot_uses_the_claimed_id_and_reports_a_lost_label_without_retrying(self):
        reply = self.recorded_app()
        snapshot = "20261226-120002.snapshot"
        title = "테스트 / Before Update"
        async with self.client("--vm", self.vm, "--allow", "snapshot") as client:
            for bad in ["   ", "--help", "a\nb"]:
                await self.call(client, "snapshot_create", name=bad, error=True)
            self.assertFalse(self.fixture.calls)
            reply.write_text(json.dumps(dict(complete=True, snapshotID=snapshot, warning="private /path")))
            data = await self.call(client, "snapshot_create", name=title)
            self.assertEqual(data["snapshotId"], snapshot)
            self.assertTrue(data["complete"])
            self.assertIn("name", data["warning"])
            self.assertNotIn("private", str(data))
            self.assertEqual([args[1:-3] for args in self.fixture.calls], [["snapshot-create", self.vm, "--name", title]])

    async def test_unavailable_snapshots_are_not_empty_and_an_uncertain_create_is_not_replayed(self):
        reply = self.refusing_app()
        async with self.client("--vm", self.vm, "--allow", "snapshot") as client:
            reply.write_text(json.dumps(dict(complete=False, snapshots=[])))
            listing = await self.call(client, "status", about="snapshots", error=True)
            self.assertNotIn("snapshots", listing)
            self.assertIn("drive", listing["error"])
            cases = [
                (dict(unavailableReason="BridgeVM can’t find this VM’s folder. Reconnect its drive before creating a snapshot."), "Reconnect"),
                (dict(unavailableReason="Open the VM from the BridgeVM library to use snapshots."), "library"),
                (dict(unavailableReason="BridgeVM can’t access the VM’s system disk or boot settings. Check both files in the VM’s folder before creating a snapshot."), "system disk"),
                (dict(unavailableReason="The VM is suspended. Start it and shut it down."), "suspended"),
                (dict(unavailableReason="Shutdown discards changes to the system disk. /private/helper"), "outside the VM"),
                (dict(unavailableReason="The VM is suspended. Start it and copy important files outside the VM /private"), "Start it and copy important files outside the VM"),
                (dict(unavailableReason="Shut down the VM and wait for other operations to finish before creating a snapshot."), "paused"),
                (dict(cancelSignal=15, unavailableReason="Canceled; no partial snapshot was added."), "canceled"),
                (dict(unavailableReason="/private/helper failed", snapshotPath="/private/20261226-120002.snapshot"), "about: snapshots"),
                (None, "about: snapshots"),  # No reply at all.
            ]
            for fields, expected in cases:
                with self.subTest(expected=expected):
                    reply.write_text(json.dumps(dict(complete=False, detail="private", **fields)) if fields else "")
                    result = await self.call(client, "snapshot_create", error=True)
                    self.assertIn(expected, result["error"])
                    self.assertNotIn("try again", result["error"])
                    self.assertNotIn("private", str(result))
                    self.assertNotIn("snapshotId", result)
            self.assertEqual([args[1] for args in self.fixture.calls], ["snapshot-list"] + ["snapshot-create"] * len(cases))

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
            pending = asyncio.create_task(client.call_tool("bridgevm_snapshot_create", {}))
            async with asyncio.timeout(5):
                while not (root / "started").is_file():
                    await asyncio.sleep(.02)
            await self.call(client, "status", vm=self.vm)
            await self.call(client, "power", action="start", vm=self.vm, error=True)
            await self.call(client, "power", action="stop", vm=self.vm, error=True)
            pending.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await pending
            async with asyncio.timeout(5):
                while not (root / "cancelled").is_file():
                    await asyncio.sleep(.02)

    async def test_a_waiting_stop_leaves_the_other_tools_and_force_usable(self):
        program = self.fixture.bridgevm.read_text()
        first, _, rest = program.partition("\n")
        self.fixture.bridgevm.write_text(first + r'''
import json, sys, time
from pathlib import Path
root = Path(__file__).parent
if 'stop' in sys.argv:
    if '--force' in sys.argv:
        (root / 'forced').touch()
    else:
        (root / 'waiting').touch()
        while not (root / 'forced').exists():
            time.sleep(.02)
    print(json.dumps(dict(schema='bridgevm.app-stop.v2', complete=True, vmID=sys.argv[3])))
    sys.exit()
''' + rest)
        async with self.client("--vm", self.vm, "--allow", "stop", "input") as client:
            pending = asyncio.create_task(self.call(client, "power", action="stop"))
            async with asyncio.timeout(5):
                while not self.fixture.bridgevm.with_name("waiting").is_file():
                    await asyncio.sleep(.02)
            await self.call(client, "key", key="enter")
            self.assertIn("Another command", (await self.call(client, "power", action="stop", error=True))["error"])
            await self.call(client, "power", action="stop", force=True)
            await pending

    async def test_configured_ids_use_the_native_list_spelling_but_calls_must_be_exact(self):
        decomposed = unicodedata.normalize("NFD", self.vm)
        fullwidth = self.vm.replace("vm", "ｖｍ")
        async with self.client("--vm", decomposed, "--vm", self.vm, "--vm", fullwidth) as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(tools["bridgevm_status"].input_schema["properties"]["vm"]["enum"], [self.vm, fullwidth])
        async with self.client("--vm", decomposed) as client:
            for wrong in (decomposed, self.vm.upper(), fullwidth):
                refused = await self.call(client, "status", vm=wrong, error=True)
                self.assertIn("is not one of", refused["error"])
            self.assertEqual(self.fixture.calls, [])
            records = (await self.call(client, "list"))["vms"]
            self.assertEqual([r["id"] for r in records], [self.vm])
            await self.call(client, "status", vm=records[0]["id"])

    async def test_text_progress_stops_at_the_last_confirmed_request(self):
        original = vmctl_fixture.reply
        def lose_second(command):
            label, output = original(command)
            if command.startswith("TEXTINPUT ") and len(self.fixture.commands) == 3:
                output = "after 99 confirmed codepoints"
            return label, output

        async with self.client("--vm", self.vm, "--allow", "input") as client:
            with patch.object(vmctl_fixture, "reply", lose_second):
                result = await self.call(client, "text", vm=self.vm, text="🙂" * 1000 + "한", error=True)
            self.assertEqual(result["confirmedCodepoints"], 1000)
            self.assertNotIn("note", result)
            self.assertIn("not replayed", result["error"])
            self.assertEqual(len(self.fixture.commands), 3)  # refused, taken as keys, unconfirmed rest; no replay

    async def test_scoped_runtime_and_guest_round_trip(self):
        async with self.client("--vm", self.vm, "--allow", "lifecycle", "--allow", "input",
                               "--allow", "screen", "--allow", "exec", "--allow", "stop") as client:
            tools = {t.name: t for t in (await client.list_tools()).tools}
            self.assertEqual(tools["bridgevm_text"].input_schema["properties"]["vm"]["enum"], [self.vm])
            self.assertFalse(tools["bridgevm_exec"].annotations.read_only_hint)
            await self.call(client, "power", action="stop", vm="other-vm", error=True)
            await self.call(client, "status", vm="other-vm", error=True)
            await self.call(client, "snapshot_create", vm=self.vm, error=True)
            await self.call(client, "key", vm=self.vm, key="enter", repeat=2, error=True)
            await self.call(client, "key", vm=self.vm, key="down:ctrl", error=True)
            self.assertEqual(self.fixture.calls, [])
            inventory = await self.call(client, "list")
            self.assertEqual([r["id"] for r in inventory["vms"]], [self.vm])
            status = await self.call(client, "status", vm=self.vm)
            self.assertTrue(status["guestReady"])
            for private in ("fixture-run", "fixture-app", "ownedProcess", str(self.fixture.library)):
                self.assertNotIn(private, json.dumps(status))
            await self.call(client, "power", action="pause", vm=self.vm)
            await self.call(client, "key", vm=self.vm, key="enter", error=True)
            self.assertEqual(self.fixture.commands, [])
            await self.call(client, "power", action="resume", vm=self.vm)
            await self.call(client, "wait_guest", vm=self.vm)
            await self.call(client, "key", vm=self.vm, key="enter")
            typed = await self.call(client, "text", vm=self.vm, text="한🙂")
            self.assertEqual(typed["confirmedCodepoints"], 2)
            output = await self.call(client, "exec", vm=self.vm, script="Write-Output 'fixture'")
            self.assertEqual(output["output"], vmctl_fixture.EXEC_OUTPUT)
            self.assertEqual([line.split()[0] for line in self.fixture.commands],
                             ["KEYINPUT", "TEXTINPUT", "TEXTINPUT", "powershell.exe"])
            decoded = [base64.b64decode(line.split()[2]).decode() for line in self.fixture.commands[:4] if "INPUT " in line]
            self.assertEqual(decoded, ["enter", "한🙂", "한🙂"])
            frame = await client.call_tool("bridgevm_screenshot", {"vm": self.vm})
            self.assertFalse(frame.is_error, frame.content[0])
            self.assertNotIn("output", frame.structured_content)
            self.assertEqual(frame.structured_content["width"], 2)
            self.assertTrue(base64.b64decode(frame.content[1].data).startswith(b"\x89PNG\r\n\x1a\n"))
            region = dict(x=1, y=0, width=1, height=1)
            tile = await client.call_tool("bridgevm_screenshot", {"vm": self.vm, "crop": region})
            self.assertFalse(tile.is_error, tile.content[0])
            meta = tile.structured_content
            self.assertEqual([meta[k] for k in ("cropX", "cropY", "width", "height")], [1, 0, 1, 1])
            self.assertEqual(base64.b64decode(tile.content[1].data)[16:24], (1).to_bytes(4, "big") * 2)
            for crop in (dict(region, x=2), dict(region, width=0), dict(region, x=1.0),
                         dict(region, extra=True), {"x": 1}):
                await self.call(client, "screenshot", vm=self.vm, crop=crop, error=True)
            await self.call(client, "power", action="start", vm=self.vm, force=True, error=True)
            await self.call(client, "power", action="stop", vm=self.vm, force=True)
            self.assertIn("--force", self.fixture.calls[-1])
            await self.call(client, "power", action="start", vm=self.vm)
            await self.call(client, "wait_guest", vm=self.vm)


if __name__ == "__main__":
    unittest.main()
