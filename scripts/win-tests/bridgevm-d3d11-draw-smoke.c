/* BridgeVM guest D3D11 draw proof.
 *
 *   bridgevm-d3d11-draw-smoke.exe [--virtio | --warp] [NONCE_HEX]
 *
 * Draws a fullscreen triangle offscreen on the first non-software DXGI
 * adapter; --virtio accepts only the VirtIO GPU's own driver (vendor 1af4),
 * not DXVK, which reports the host GPU's vendor. The pixel shader computes
 * a pattern from NONCE_HEX and the pixel
 * position; every pixel is read back and compared with the same arithmetic on
 * the CPU, so neither a clear nor a result from another run can pass.
 *
 * Exit 0 (PASS) needs a non-software adapter behind the device and all pixels
 * right. --warp is the negative control: the same draw on Microsoft's software
 * renderer must report correct pixels, software=1 and exit 3, never PASS.
 *
 * It uses whatever d3d11.dll/dxgi.dll the loader resolves (the inbox runtime
 * with the installed display driver, or DXVK DLLs beside this exe) and prints
 * the modules that device creation and the draw loaded.
 */

#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#define INITGUID
#include <windows.h>
#include <d3d11.h>
#include <dxgi.h>
#include <psapi.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bridgevm-d3d11-proof.h"

typedef HRESULT(WINAPI *d3d_compile_fn)(
    LPCVOID, SIZE_T, LPCSTR, const void *, void *, LPCSTR,
    LPCSTR, UINT, UINT, ID3D10Blob **, ID3D10Blob **);

static int fail_hr(const char *step, HRESULT hr) {
  printf("BV-D3D11-DRAW-FAIL step=%s hr=0x%08lx\n", step, (unsigned long)hr);
  return 1;
}

static void print_module_path(const char *name) {
  char path[MAX_PATH] = "<not loaded>";
  HMODULE module = GetModuleHandleA(name);
  if (module) GetModuleFileNameA(module, path, sizeof(path));
  printf("BV-D3D11-DRAW-MODULE %s=%s\n", name, path);
}

static HMODULE modules_before[1024];
static DWORD modules_before_count;

static DWORD list_modules(HMODULE *modules, DWORD capacity) {
  DWORD bytes = 0;
  if (!K32EnumProcessModules(GetCurrentProcess(), modules,
                             capacity * sizeof(*modules), &bytes))
    return 0;
  bytes /= sizeof(*modules);
  return bytes < capacity ? bytes : capacity;
}

/* The user-mode driver (or d3d10warp.dll) is among these. */
static void print_new_modules(void) {
  static HMODULE now[1024];
  const DWORD count = list_modules(now, 1024);
  for (DWORD i = 0; i < count; ++i) {
    DWORD j = 0;
    while (j < modules_before_count && modules_before[j] != now[i]) ++j;
    char path[MAX_PATH];
    if (j == modules_before_count &&
        GetModuleFileNameA(now[i], path, sizeof(path)))
      printf("BV-D3D11-DRAW-LOADED %s\n", path);
  }
}

static void print_adapter(const char *kind, const DXGI_ADAPTER_DESC1 *desc) {
  printf("BV-D3D11-DRAW-%s vendor=0x%04x device=0x%04x flags=0x%x "
         "software=%d desc=%ls\n",
         kind, desc->VendorId, desc->DeviceId, desc->Flags,
         bv_adapter_is_software(desc->VendorId, desc->DeviceId, desc->Flags),
         desc->Description);
}

/* The default adapter can be the Basic Render Driver even with a working GPU
 * driver installed, so pick one explicitly. */
static IDXGIAdapter1 *first_hardware_adapter(int virtio) {
  IDXGIFactory1 *factory = NULL;
  IDXGIAdapter1 *chosen = NULL, *adapter = NULL;
  if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&factory)))
    return NULL;
  for (UINT i = 0; SUCCEEDED(IDXGIFactory1_EnumAdapters1(factory, i, &adapter));
       ++i) {
    DXGI_ADAPTER_DESC1 desc;
    if (SUCCEEDED(IDXGIAdapter1_GetDesc1(adapter, &desc))) {
      print_adapter("CANDIDATE", &desc);
      if (!chosen && (!virtio || desc.VendorId == BV_VENDOR_VIRTIO) &&
          !bv_adapter_is_software(desc.VendorId, desc.DeviceId, desc.Flags)) {
        chosen = adapter;
        continue;
      }
    }
    IDXGIAdapter1_Release(adapter);
  }
  IDXGIFactory1_Release(factory);
  return chosen;
}

/* The adapter behind the device that executes the draw, not the requested one. */
static HRESULT device_adapter(ID3D11Device *device, DXGI_ADAPTER_DESC1 *desc) {
  IDXGIDevice *dxgi = NULL;
  IDXGIAdapter *adapter = NULL;
  IDXGIAdapter1 *adapter1 = NULL;
  HRESULT hr =
      ID3D11Device_QueryInterface(device, &IID_IDXGIDevice, (void **)&dxgi);
  if (SUCCEEDED(hr)) hr = IDXGIDevice_GetAdapter(dxgi, &adapter);
  if (SUCCEEDED(hr))
    hr = IDXGIAdapter_QueryInterface(adapter, &IID_IDXGIAdapter1,
                                     (void **)&adapter1);
  if (SUCCEEDED(hr)) hr = IDXGIAdapter1_GetDesc1(adapter1, desc);
  if (adapter1) IDXGIAdapter1_Release(adapter1);
  if (adapter) IDXGIAdapter_Release(adapter);
  if (dxgi) IDXGIDevice_Release(dxgi);
  return hr;
}

struct vertex {
  float position[2];
};

int main(int argc, char **argv) {
  const int warp = argc > 1 && strcmp(argv[1], "--warp") == 0;
  const int virtio = argc > 1 && strcmp(argv[1], "--virtio") == 0;
  const int options = warp + virtio;
  uint32_t nonce = GetTickCount() ^ (GetCurrentProcessId() << 16);
  if (argc > 2 + options) {
    fprintf(stderr, "usage: bridgevm-d3d11-draw-smoke [--virtio | --warp] "
                    "[NONCE_HEX]\n");
    return 2;
  }
  if (argc == 2 + options) {
    const char *hex = argv[1 + options];
    if (!*hex || strlen(hex) > 8 || hex[strspn(hex, "0123456789abcdefABCDEF")]) {
      fprintf(stderr, "NONCE_HEX must be up to 8 hex digits\n");
      return 2;
    }
    nonce = strtoul(hex, NULL, 16);
  }
  setvbuf(stdout, NULL, _IONBF, 0); /* keep what a driver crash cuts short */
  /* Default draws through a real vertex buffer + input layout; BV_DRAW_NOVB=1
   * switches to the SV_VertexID fullscreen triangle with no vertex bindings.
   * On a DXVK built with the nullDescriptor requirement relaxed, comparing the
   * two isolates whether null-binding handling breaks rasterization. */
  const int no_vertex_buffer =
      GetEnvironmentVariableA("BV_DRAW_NOVB", NULL, 0) != 0;
  static const char vs_vb_source[] =
      "float4 main(float2 position : POSITION) : SV_POSITION {"
      "  return float4(position, 0.0, 1.0);"
      "}";
  static const char vs_novb_source[] =
      "float4 main(uint id : SV_VertexID) : SV_POSITION {"
      "  float2 p = float2(float((id << 1) & 2), float(id & 2));"
      "  return float4(p * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);"
      "}";
  const char *vs_source = no_vertex_buffer ? vs_novb_source : vs_vb_source;
  /* Keep in step with bv_expected_pixel. */
  static const char ps_source[] =
      "cbuffer Params : register(b0) { uint nonce; uint3 pad; }"
      "float4 main(float4 pos : SV_POSITION) : SV_TARGET {"
      "  uint2 p = (uint2)pos.xy;"
      "  uint v = (p.x * 73856093u) ^ (p.y * 19349663u) ^ nonce;"
      "  v ^= v >> ((p.y & 1u) != 0u ? 8u : 13u);"
      "  return float4(v & 255u, (v >> 8) & 255u, (v >> 16) & 255u, 255u)"
      "         / 255.0;"
      "}";
  static const struct vertex vertices[3] = {
      {{-1.0f, -1.0f}}, {{-1.0f, 3.0f}}, {{3.0f, -1.0f}}};

  ID3D11Device *device = NULL;
  ID3D11DeviceContext *context = NULL;
  ID3D11Texture2D *target = NULL, *staging = NULL;
  ID3D11RenderTargetView *view = NULL;
  ID3D11VertexShader *vs = NULL;
  ID3D11PixelShader *ps = NULL;
  ID3D11InputLayout *layout = NULL;
  ID3D11Buffer *vertex_buffer = NULL, *constants = NULL;
  ID3D10Blob *vs_blob = NULL, *ps_blob = NULL;
  D3D_FEATURE_LEVEL got_level = 0;
  HRESULT hr;

  static const D3D_FEATURE_LEVEL levels[] = {
      D3D_FEATURE_LEVEL_11_1,
      D3D_FEATURE_LEVEL_11_0,
      D3D_FEATURE_LEVEL_10_1,
      D3D_FEATURE_LEVEL_10_0,
  };
  printf("BV-D3D11-DRAW-REQUEST driver=%s nonce=%08x\n",
         warp ? "warp" : virtio ? "virtio" : "hardware", nonce);
  IDXGIAdapter1 *adapter = warp ? NULL : first_hardware_adapter(virtio);
  if (!warp && !adapter) {
    puts("BV-D3D11-DRAW-FAIL step=no-matching-adapter");
    return 1;
  }
  modules_before_count = list_modules(modules_before, 1024);
  hr = D3D11CreateDevice((IDXGIAdapter *)adapter,
                         warp ? D3D_DRIVER_TYPE_WARP : D3D_DRIVER_TYPE_UNKNOWN,
                         NULL, 0, levels, sizeof(levels) / sizeof(levels[0]),
                         D3D11_SDK_VERSION, &device, &got_level, &context);
  if (adapter) IDXGIAdapter1_Release(adapter);
  if (FAILED(hr)) return fail_hr("create-device", hr);
  printf("BV-D3D11-DRAW-DEVICE feature_level=0x%04x mode=%s\n", got_level,
         no_vertex_buffer ? "novb" : "vb");
  print_module_path("d3d11.dll");
  print_module_path("dxgi.dll");

  DXGI_ADAPTER_DESC1 desc;
  hr = device_adapter(device, &desc);
  if (FAILED(hr)) return fail_hr("device-adapter", hr);
  print_adapter("ADAPTER", &desc);
  const int software =
      bv_adapter_is_software(desc.VendorId, desc.DeviceId, desc.Flags);

  HMODULE compiler_module = LoadLibraryA("d3dcompiler_47.dll");
  if (!compiler_module)
    return fail_hr("load-compiler", HRESULT_FROM_WIN32(GetLastError()));
  d3d_compile_fn compile =
      (d3d_compile_fn)GetProcAddress(compiler_module, "D3DCompile");
  if (!compile)
    return fail_hr("find-compiler", HRESULT_FROM_WIN32(GetLastError()));

  hr = compile(vs_source, strlen(vs_source), "bv-d3d11-vs", NULL, NULL, "main",
               "vs_4_0", 0, 0, &vs_blob, NULL);
  if (FAILED(hr)) return fail_hr("compile-vs", hr);
  hr = compile(ps_source, strlen(ps_source), "bv-d3d11-ps", NULL, NULL, "main",
               "ps_4_0", 0, 0, &ps_blob, NULL);
  if (FAILED(hr)) return fail_hr("compile-ps", hr);
  hr = ID3D11Device_CreateVertexShader(
      device, ID3D10Blob_GetBufferPointer(vs_blob),
      ID3D10Blob_GetBufferSize(vs_blob), NULL, &vs);
  if (FAILED(hr)) return fail_hr("create-vs", hr);
  hr = ID3D11Device_CreatePixelShader(
      device, ID3D10Blob_GetBufferPointer(ps_blob),
      ID3D10Blob_GetBufferSize(ps_blob), NULL, &ps);
  if (FAILED(hr)) return fail_hr("create-ps", hr);

  if (!no_vertex_buffer) {
    const D3D11_INPUT_ELEMENT_DESC element = {
        "POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0,
        D3D11_INPUT_PER_VERTEX_DATA, 0};
    hr = ID3D11Device_CreateInputLayout(
        device, &element, 1, ID3D10Blob_GetBufferPointer(vs_blob),
        ID3D10Blob_GetBufferSize(vs_blob), &layout);
    if (FAILED(hr)) return fail_hr("create-layout", hr);
    D3D11_BUFFER_DESC desc = {0};
    D3D11_SUBRESOURCE_DATA data = {0};
    desc.ByteWidth = sizeof(vertices);
    desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    data.pSysMem = vertices;
    hr = ID3D11Device_CreateBuffer(device, &desc, &data, &vertex_buffer);
    if (FAILED(hr)) return fail_hr("create-vertex-buffer", hr);
  }

  {
    const uint32_t params[4] = {nonce, 0, 0, 0};
    D3D11_BUFFER_DESC desc = {0};
    D3D11_SUBRESOURCE_DATA data = {0};
    desc.ByteWidth = sizeof(params);
    desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    data.pSysMem = params;
    hr = ID3D11Device_CreateBuffer(device, &desc, &data, &constants);
    if (FAILED(hr)) return fail_hr("create-constants", hr);
  }

  D3D11_TEXTURE2D_DESC texture_desc = {0};
  texture_desc.Width = 64;
  texture_desc.Height = 64;
  texture_desc.MipLevels = 1;
  texture_desc.ArraySize = 1;
  texture_desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
  texture_desc.SampleDesc.Count = 1;
  texture_desc.Usage = D3D11_USAGE_DEFAULT;
  texture_desc.BindFlags = D3D11_BIND_RENDER_TARGET;
  hr = ID3D11Device_CreateTexture2D(device, &texture_desc, NULL, &target);
  if (FAILED(hr)) return fail_hr("create-target", hr);
  hr = ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)target,
                                           NULL, &view);
  if (FAILED(hr)) return fail_hr("create-rtv", hr);
  {
    D3D11_TEXTURE2D_DESC staging_desc = texture_desc;
    staging_desc.Usage = D3D11_USAGE_STAGING;
    staging_desc.BindFlags = 0;
    staging_desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    hr = ID3D11Device_CreateTexture2D(device, &staging_desc, NULL, &staging);
  }
  if (FAILED(hr)) return fail_hr("create-staging", hr);

  /* Alpha 0 never matches an expected pixel, so undrawn ones count as bad. */
  const FLOAT clear[4] = {0, 0, 0, 0};
  D3D11_VIEWPORT viewport = {0, 0, 64, 64, 0.0f, 1.0f};
  ID3D11DeviceContext_OMSetRenderTargets(context, 1, &view, NULL);
  ID3D11DeviceContext_RSSetViewports(context, 1, &viewport);
  ID3D11DeviceContext_IASetPrimitiveTopology(
      context, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  if (!no_vertex_buffer) {
    UINT stride = sizeof(struct vertex), offset = 0;
    ID3D11DeviceContext_IASetInputLayout(context, layout);
    ID3D11DeviceContext_IASetVertexBuffers(context, 0, 1, &vertex_buffer,
                                           &stride, &offset);
  }
  ID3D11DeviceContext_VSSetShader(context, vs, NULL, 0);
  ID3D11DeviceContext_PSSetShader(context, ps, NULL, 0);
  ID3D11DeviceContext_PSSetConstantBuffers(context, 0, 1, &constants);
  ID3D11DeviceContext_ClearRenderTargetView(context, view, clear);
  ID3D11DeviceContext_Draw(context, 3, 0);
  ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)staging,
                                   (ID3D11Resource *)target);

  ID3D11Query *event_query = NULL;
  {
    D3D11_QUERY_DESC query_desc = {D3D11_QUERY_EVENT, 0};
    hr = ID3D11Device_CreateQuery(device, &query_desc, &event_query);
  }
  if (FAILED(hr)) return fail_hr("create-event-query", hr);
  ID3D11DeviceContext_End(context, (ID3D11Asynchronous *)event_query);
  ID3D11DeviceContext_Flush(context);
  {
    BOOL gpu_done = FALSE;
    DWORD start_ms = GetTickCount();
    DWORD waited_ms = 0;
    HRESULT query_hr = S_FALSE;
    while (waited_ms < 10000) {
      query_hr = ID3D11DeviceContext_GetData(
          context, (ID3D11Asynchronous *)event_query, &gpu_done,
          sizeof(gpu_done), 0);
      if (query_hr == S_OK && gpu_done) break;
      if (FAILED(query_hr)) break;
      Sleep(50);
      waited_ms = GetTickCount() - start_ms;
    }
    printf("BV-D3D11-DRAW-EVENT hr=0x%08lx done=%d waited_ms=%lu\n",
           (unsigned long)query_hr, gpu_done ? 1 : 0,
           (unsigned long)waited_ms);
    if (query_hr != S_OK || !gpu_done) return fail_hr("gpu-event", query_hr);
  }
  ID3D11Query_Release(event_query);

  D3D11_MAPPED_SUBRESOURCE mapped;
  hr = ID3D11DeviceContext_Map(context, (ID3D11Resource *)staging, 0,
                               D3D11_MAP_READ, 0, &mapped);
  if (FAILED(hr)) return fail_hr("map-staging", hr);

  const uint32_t bad = bv_bad_pixels(mapped.pData, mapped.RowPitch, 64, nonce);
  uint32_t center;
  memcpy(&center, (const uint8_t *)mapped.pData + 32 * mapped.RowPitch + 32 * 4,
         sizeof(center));
  ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)staging, 0);
  print_new_modules();

  hr = ID3D11Device_GetDeviceRemovedReason(device);
  printf("BV-D3D11-DRAW-RESULT nonce=%08x center=%08x expected_center=%08x "
         "good_pixels=%u bad_pixels=%u software=%d removed_reason=0x%08lx\n",
         nonce, center, bv_expected_pixel(nonce, 32, 32), 64 * 64 - bad, bad,
         software, (unsigned long)hr);
  if (FAILED(hr)) return fail_hr("device-removed", hr);

  if (vertex_buffer) ID3D11Buffer_Release(vertex_buffer);
  ID3D11Buffer_Release(constants);
  if (layout) ID3D11InputLayout_Release(layout);
  ID3D11PixelShader_Release(ps);
  ID3D11VertexShader_Release(vs);
  ID3D10Blob_Release(ps_blob);
  ID3D10Blob_Release(vs_blob);
  ID3D11RenderTargetView_Release(view);
  ID3D11Texture2D_Release(staging);
  ID3D11Texture2D_Release(target);
  ID3D11DeviceContext_Release(context);
  ID3D11Device_Release(device);
  FreeLibrary(compiler_module);

  if (bad) {
    puts("BV-D3D11-DRAW-FAIL step=verify");
    return 1;
  }
  if (warp && software) {
    puts("BV-D3D11-DRAW-SOFTWARE-CONTROL pixels are right, renderer is software");
    return 3;
  }
  if (warp || software || (virtio && desc.VendorId != BV_VENDOR_VIRTIO)) {
    puts("BV-D3D11-DRAW-FAIL step=adapter-class");
    return 1;
  }
  puts("BV-D3D11-DRAW-PASS");
  return 0;
}
