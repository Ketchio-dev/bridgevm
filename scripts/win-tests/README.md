# BridgeVM Windows Direct3D probes

Build the Windows ARM64 probes on macOS with:

```sh
scripts/build-hvf-windows-d3d10-smoke.sh
```

`bridgevm-d3d10-smoke.exe` verifies initialized-texture copy/readback and RTV
clear/readback. Its default binds the RTV; `--unbound` clears an RTV that is
not bound to the pipeline.

`bridgevm-d3d10-draw-smoke.exe` dynamically loads the Windows inbox
`d3dcompiler_47.dll`, compiles VS/PS 4.0 shaders, draws a fullscreen magenta
triangle, and verifies the 64x64 staging readback. It must not pass unless the
draw result is present; a clear-only or zero-filled result fails.

`bridgevm-d3d11-draw-smoke.exe [--virtio | --warp] [NONCE_HEX]` draws a pattern
computed from the nonce and checks all 4096 pixels. It never uses the default
adapter, which can be the Basic Render Driver on a guest with working 3D.

- `--virtio` accepts only the VirtIO GPU's own driver: exit 0 and
  `BV-D3D11-DRAW-PASS`.
- With no option it takes the first adapter that is not software, which is what
  DXVK needs.
- `--warp` is the negative control: right pixels from Microsoft's software
  renderer must exit 3 with `BV-D3D11-DRAW-SOFTWARE-CONTROL`, never PASS.

On the Mac, the VM's `run.log` names the program that reached the renderer:
`npt: created Neptune context N (bridgevm-d3d11-draw-smoke.exe)`.

Its adapter and pixel rules have a host test:
`python3 scripts/win-tests/test-d3d11-proof.py`.

`bridgevm-debug-runner.exe PROGRAM` captures `OutputDebugString` messages from
one child process and returns the child's exit code.
