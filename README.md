# pciebench

**English** · [Deutsch](README.de.md)

PCIe bandwidth tests for Linux, in two parts:

1. **`pciebench`**: a Vulkan command-line tool written in C. It measures the maximum PCIe bandwidth between system RAM and VRAM, similar to the *PCI Express feature test* in 3DMark.
2. **`godot/`**: a Godot 4 benchmark that measures how much of that bandwidth actually reaches a real game engine. Every frame uploads data that the scene really renders.

Together they answer one question: **Does a game notice the PCIe generation (Gen3/Gen4/Gen5), and at what point?**

> Version 0.1.0 · Status: experimental. Developed and measured on a single system (see [Test system](#test-system)). Results from other hardware are very welcome.

## Motivation

It started with a simple question: **Is my graphics card really running at PCIe Gen5, or only at Gen4?** Board, CPU and GPU all support Gen5, but the card sits on a riser cable, and there had just been a BIOS update. I needed a tool that shows on Linux, without ambiguity, which link rate is actually in use, including under load. That makes it possible to narrow down or rule out a BIOS or riser cable problem.

Linux had no counterpart to the 3DMark PCIe test, so `pciebench` was born. It showed right away that the slot runs at **Gen4 instead of Gen5** ("downgraded"), under Windows as well. The cause (riser cable or BIOS) is still being narrowed down.

That raised a second question: **Does it matter in practice at all?** The Godot benchmark was built to answer it.

---

## Contents

- [Motivation](#motivation)
- [pciebench (CLI)](#pciebench-cli)
- [Godot benchmark](#godot-benchmark)
- [Results](#results)
- [Lowering the link rate for tests](#lowering-the-link-rate-for-tests)
- [Compatibility](#compatibility)
- [Limitations](#limitations)
- [License](#license)

---

## pciebench (CLI)

### What it measures

| Test | Description |
|---|---|
| `h2d` | Host → GPU (upload) via DMA (`vkCmdCopyBuffer`). Comparable to the 3DMark result. |
| `d2h` | GPU → host (readback) |
| `bidir` | Both directions at the same time on two queues |
| `rebar` | CPU writes to and reads from VRAM directly through the BAR (Resizable BAR / SAM) |

In addition:
- **Data integrity:** before measuring, a pattern is copied host → VRAM → host and compared.
- **PCIe path** from the root port to the GPU, read from sysfs once at idle and once under load. The link rate is dynamic, so only the value under load is meaningful.
- **Theoretical link bandwidth** and efficiency in %.
- **Timing:** GPU timestamps when available, wall clock otherwise.
- **Output:** text or JSON (`-j`).

Unit: GB/s = 10⁹ bytes/s, as in 3DMark.

### Build

```fish
sudo pacman -S --needed vulkan-headers vulkan-icd-loader base-devel
make
```

### Usage

```fish
./pciebench                    # all tests
./pciebench -t h2d             # upload only (comparable to 3DMark)
./pciebench -t h2d -d 15       # longer measurement
./pciebench -q compute         # force queue type (auto|transfer|compute|graphics)
./pciebench -j                 # JSON output
./pciebench --list             # list Vulkan devices
./pciebench -h                 # all options
```

### Reading the PCIe path

The line that counts is the **root port** (first entry in the path). AMD and Intel Arc cards have an internal PCIe switch. The link values behind that switch are virtual and say nothing about the slot. If the link shows `downgraded` under load, or a lower rate than its maximum, the usual suspects are:
- riser cable
- BIOS setting
- card seating
- signal integrity

---

## Godot benchmark

The benchmark renders a procedural meadow with up to ~6.7 million grass blades. Their instance data is **uploaded again every frame** (`MultiMesh.buffer`), the way a game streams dynamic data.

### What it measures

- **`wall`:** uploaded data × FPS. This is the number that matters.
- **Per-frame breakdown:** CPU time to set the buffer, GPU render time, expected DMA time.
- **Upload sizes:** 64 / 128 / 256 / 512 MiB per frame.
- **Two upload variants:**
  - **A-naive:** `MultiMesh.buffer` without a fixed bounding box
  - **A-optimized:** additionally with `MultiMesh.custom_aabb`
- **Logged alongside:** PCIe link state (root port, plus `pp_dpm_pcie` on AMD). Downgrades are recorded with time and phase.
- **Reference:** `pciebench` is run in the same link state for comparison.
- **Verdict per size:** limited by PCIe, by the CPU copy, by staging, or by rendering.

### Requirements

- Godot 4.8 with the Forward+ renderer (Vulkan)
- `pciebench` built in the project directory

### Usage

```fish
# record a measurement point at the current link rate (new comparison table)
godot --path godot -- --link-test --lt-reset --label=gen4

# append another point, e.g. after changing the link rate
godot --path godot -- --link-test --label=gen3

# regenerate the report only, without measuring
godot --path godot -- --link-test --lt-show
```

Output:
- `godot/results/linktest_points.json`: all measurement points
- `godot/results/linktest_report.html`: comparison report with verdicts, threshold and projections

Details on structure, options and methodology: [`godot/README.md`](godot/README.md).

---

## Results

Measured on the [test system](#test-system), upload variant **A-optimized**. All values in GB/s.

### Reference: pciebench (DMA)

| Link | h2d | CPU → VRAM (BAR) |
|---|---|---|
| Gen3 x16 | 14.39 | 11.34 |
| Gen4 x16 | 28.74 | 22.38 |

### Godot: link rate × staging buffer

| Link | Staging | 64 MiB | 128 MiB | 256 MiB | 512 MiB |
|---|---|---|---|---|---|
| Gen3 x16 | 640 MiB | 12.87 (PCIe) | – | – | – |
| Gen4 x16 | 640 MiB | 16.43 | 17.08 | 17.92 | 12.92 (staging) |
| Gen4 x16 | 1536 MiB | – | – | 17.93 | 18.54 |
| Gen4 x16 | **128 MiB (Godot default)** | 16.48 | 12.06 | 12.50 | 12.81 |

Unless noted, the size is limited by the CPU copy.

### Findings

1. **Set `custom_aabb` on the `MultiMesh` resource.** Without a fixed bounding box, Godot recomputes the AABB over all instances on every `set_buffer`, on a single core. That caps uploads at ~3 GB/s. With `custom_aabb` it reaches ~18 GB/s (**6.5×**). Note: the property of the same name on `MultiMeshInstance3D` does not prevent this.

2. **With a large enough staging buffer, the CPU copy is the limit, not PCIe.** Godot copies upload data with `memcpy` on one thread into a host-memory staging buffer (~19 GB/s), then the GPU transfers it via DMA. At Gen4 x16 the DMA transfer (28.7 GB/s) has headroom, so Gen5 would not help here.

3. **With Godot's default staging buffer (128 MiB), uploads depend on the link rate.** Above ~64 MiB per frame, copy and transfer run one after the other instead of overlapping. Throughput then follows `1 / (1/CPU copy + 1/DMA)`: 11.8 GB/s predicted, 12.1–12.8 GB/s measured.
   **Fix:** set `rendering/rendering_device/staging_buffer/max_size_mb` to at least twice the per-frame upload (+43 % at 512 MiB).

4. **Threshold:** between Gen3 x16 and Gen4 x16, the bottleneck moves from the PCIe link to the CPU copy, given a large enough staging buffer.

### Gen5 projection (not measured)

| Scenario | Gen4 measured | Gen5 expected |
|---|---|---|
| Optimized project (staging ≥ 2× upload) | 17.9–18.5 | unchanged (CPU copy stays the limit) |
| Godot default, uploads > 64 MiB/frame | 12.1–12.8 | ≈ 14.5 (+13 to +20 %) |

A Gen5 measurement to verify this is still pending.

### What this means for games

Games usually upload far less per frame than this test does. At 60 FPS, 16 GB/s is about 280 MB per frame. For a card with an x16 link and enough VRAM, Gen4 is not the bottleneck in practice. The PCIe rate mainly becomes noticeable in these cases:
- very heavy data streaming
- cards with only an x8 link
- when VRAM runs out

### Test system

| Component | |
|---|---|
| Board / CPU | Minisforum BD790i, Ryzen 9 7945HX |
| GPU | AMD Radeon RX 9070 XT (RDNA4), on a riser cable |
| RAM | 64 GB DDR5-5600 |
| OS | CachyOS, kernel linux-cachyos |
| Driver | Mesa 26.3 (RADV), Vulkan 1.4 |
| Engine | Godot 4.8 stable |

---

## Lowering the link rate for tests

On RDNA4 (SMU 14), the PCIe level cannot be changed at runtime through `pp_dpm_pcie`. For comparison runs, the kernel parameter `amdgpu.pcie_gen_cap` works. It only takes effect at boot.

| Target | Value |
|---|---|
| up to Gen3 | `amdgpu.pcie_gen_cap=0x00070007` |
| Gen1 only | `amdgpu.pcie_gen_cap=0x00010001` |

With GRUB:
1. Back up `/etc/default/grub`.
2. Append the value to `GRUB_CMDLINE_LINUX_DEFAULT`.
3. Run `grub-mkconfig -o /boot/grub/grub.cfg` and reboot.
4. Check:
   ```fish
   cat /sys/module/amdgpu/parameters/pcie_gen_cap
   cat /sys/bus/pci/devices/0000:00:01.1/current_link_speed
   ```
   The root port PCI address is specific to the test system and needs to be adjusted.

**Revert after testing**, otherwise the graphics card stays throttled in games too.

---

## Compatibility

| | Status |
|---|---|
| Linux, Vulkan ≥ 1.2 | required (sysfs for the PCIe path) |
| AMD (RADV) | tested |
| NVIDIA (proprietary), Intel Arc (ANV) | should work, **untested** |
| Integrated GPUs | run, but measure memory bandwidth instead of PCIe (flagged in the output) |
| Windows | not supported |

Known differences between drivers and GPUs:
- **Transfer queue:** RADV does not expose a dedicated transfer queue family by default, so copies run on compute queues. NVIDIA exposes dedicated copy engines.
- **`pp_dpm_pcie`:** amdgpu only, and optional.
- **ReBAR:** considered active when the CPU-visible VRAM region covers at least 90 % of VRAM.

---

## Limitations

- One test system, one GPU, one driver.
- One upload pattern: MultiMesh instance data from a single thread. Engines that upload from several threads or use zero-copy paths may hit different limits. Godot's `DYNAMIC_PERSISTENT` path, which skips the staging copy, is not usable from GDScript in 4.8 (details in [`godot/README.md`](godot/README.md)).
- Measured GPU render times cover the draw passes only, not the upload transfer.
- During staging stalls, Godot reports implausible render times. The report flags them and leaves them out of the verdict.

---

## License

GNU General Public License v3.0 or later (GPL-3.0-or-later), see [`LICENSE`](LICENSE).
