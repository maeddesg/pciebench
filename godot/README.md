# pciebench-godot

> Version 0.1.0 · Lizenz: GPL-3.0-or-later, siehe [`../LICENSE`](../LICENSE)

Praktischer, spielnaher GPU-Upload-Benchmark in Godot 4. Misst die **tatsächliche**
CPU→GPU-Upload-Bandbreite pro Frame (so wie ein Spiel sie sieht), nicht theoretische
Werte. Als Referenz dient das C-Tool `pciebench` (`../pciebench`, Vulkan), das Host↔Device,
bidirektional und ReBAR misst und den PCIe-Link aus sysfs liest.

## Läufe

```
# Benchmark (alle Stufen)
godot --path . 

# Link-Messpunkt bei der AKTUELL anliegenden Rate (misst alle Stufen, mergt in results/)
godot --path . -- --link-test [--label=<name>]
godot --path . -- --link-test --lt-show      # nur Tabelle/HTML regenerieren, nicht messen
godot --path . -- --link-test --lt-reset      # Vergleichsdatei leeren
```

Ergebnisse: `results/linktest_points.json` (kumulativ) und `results/linktest_report.html`
(Ergebnisseite mit Vergleichstabelle, Schwelle und Prognose).

## Kompatibilität

| Bereich | Status | Anmerkung |
|---|---|---|
| **Betriebssystem** | Linux | PCIe-Link wird aus `/sys/bus/pci/devices/.../current_link_speed` gelesen (generisch). Auf anderen OS: kein sysfs → Link „n/a", Verdikt stützt sich auf das pciebench-Verhältnis. |
| **Vulkan** | ≥ 1.2 nötig | `pciebench` bricht unter 1.2 ab (braucht `hostQueryReset` für GPU-Timestamps). Godot benötigt eine Vulkan-fähige GPU. |
| **AMD (diskret)** | primär getestet (RX 9070 XT, RADV/Mesa) | Voll unterstützt. `pp_dpm_pcie` wird nur gelesen (optional, s. u.). |
| **NVIDIA / Intel (diskret)** | erwartet lauffähig, ungetestet | Queue-Wahl, Timestamp-Fallback und PCIe-Link sind herstellerneutral. ReBAR-Erkennung ist heuristisch (s. u.). |
| **Integrierte GPU (iGPU)** | erkannt, gekennzeichnet | Kein dedizierter PCIe-Link; HUD und Report weisen „kein PCIe-Link, Messung = Speicherbandbreite (UMA)" aus. |

## Bekannte Unterschiede / Fallstricke

- **AMD-spezifische Zugriffe sind optional.** `pp_dpm_pcie` (amdgpu) wird nur gelesen;
  fehlt die Datei, zeigt das Feld „n/a" ohne Fehler. Das Verdikt kommt weiterhin aus dem
  Root-Port-Link (generische sysfs) bzw. aus dem pciebench-Verhältnis.
- **PCIe-DPM-Forcing wirkt nicht überall.** Auf RDNA4/SMU14 (z. B. RX 9070 XT) ändert ein
  Schreiben in `pp_dpm_pcie` die Rate sehr wahrscheinlich **nicht** (keine per-Level-PCIe-
  DPM-Tabelle im Treiber). Niedrigere Raten als Messpunkt daher per **BIOS/UEFI** oder
  Kernel-Parameter `amdgpu.pcie_gen_cap=<wert>` (Boot-only) setzen —
  `0x00010001` = Gen1, `0x00070007` = bis Gen3 (Bitmaske, s. `amd_pcie.h`).
- **ReBAR-Erkennung in pciebench ist eine Heuristik** (`bar_heap > 512 MiB`). Auf manchen
  NVIDIA/Intel-Treibern, die den kleinen BAR-Typ mit voller Heap-Größe melden, kann sie
  fälschlich „aktiv" zeigen; auf iGPUs (UMA) ist sie bedeutungslos (alles host-sichtbar).
  Die h2d/d2h-Messungen sind davon unberührt.
- **GPU-Timestamps brauchen Vulkan 1.2 `hostQueryReset`** und `timestampValidBits > 0`.
  Fehlt das (z. B. reine Transfer-Queue mancher Treiber), fällt pciebench auf Wanduhr-Zeit
  zurück (im JSON als `"timer":"Wanduhr"` ausgewiesen) — herstellerneutral.
- **pciebench braucht `VK_EXT_pci_bus_info`** für den PCIe-Pfad. Fehlt die Erweiterung,
  wird der Link als „nicht ermittelbar" gemeldet (kein Fehler).
- **Godots Upload-Pfad** (`MultiMesh.buffer`) kopiert per `memcpy` in einen host-sichtbaren
  Staging-Puffer; die eigentliche Staging→VRAM-DMA ist asynchron. Die `set_buffer`-CPU-Zeit
  ist daher link-unabhängig (RAM-Kopie); der Link wirkt erst über Staging-Rückstau bei
  großen Uploads pro Frame. Für die idiomatische (schnelle) Variante muss
  `MultiMesh.custom_aabb` gesetzt sein, sonst rechnet Godot die AABB pro Frame neu.
- **Die vom Viewport gemessene GPU-Render-Zeit** umfasst nur die Draw-Passes, **nicht** den
  Upload-Transfer. „GPU-Upload-Anteil" wird deshalb als *nicht gemessen* gekennzeichnet.

## Verdikt-Logik (pro Stufe)

`wall ≥ 80 % von pciebench-h2d` → **PCIe-begrenzt**; sonst, wenn die (plausible) Render-GPU-Zeit
die `set_buffer`-Zeit übersteigt → **Render-begrenzt**; sonst → **CPU-Kopie-begrenzt**
(Staging-memcpy dominiert). Schwelle zentral in `Config.PCIE_BOUND_FRACTION`.

Zusätzlich, nur wenn der **Staging-Puffer < 2×N** ist (Upload passt nicht locker in einen
Frame): **Staging-begrenzt** in zwei Stufen — *voll serialisiert*, wenn die gemessene wall dem
Seriell-Modell `1/(1/CPU-Kopie + 1/h2d)` entspricht (±15 %); *teilweise serialisiert*, wenn
stattdessen `set_buffer` > 120 % des linearen Werts liegt. Die CPU-Kopie-Rate stammt aus den
nicht-stauenden Stufen des Punkts (`LinkReport.point_cpu_ref_gbs`).

**Plausibilitätsfilter:** Liegt der gemessene `render-gpu`-Wert über der Frame-Zeit (physikalisch
unmöglich, Artefakt bei Staging-Stalls), wird er im Report als *unplausibel* markiert (Rohwert in
Klammern) und geht **nicht** ins Verdikt ein.

## Ausblick: CPU-Kopie-Grenze anheben (nicht umgesetzt)

Die ~18 GB/s bei Gen4 sind eine **single-core-`memcpy`** in Host-sichtbaren Staging-Speicher,
seriell auf dem Rendering-Server-Thread. Quelltext-Befund (Godot 4.8.0, Hash `6b1d9928`):

- **Zero-Copy-Pfad existiert, ist aber nicht aus GDScript nutzbar.** `_buffer_update`
  (`servers/rendering/rendering_device.cpp:1161`) schreibt für Buffer mit
  `BUFFER_USAGE_DYNAMIC_PERSISTENT_BIT` mit **einer** `memcpy` direkt in einen persistent
  gemappten Ringpuffer (`buffer_persistent_map_advance`) + `buffer_flush` — ohne Staging-Block und
  ohne Staging→VRAM-GPU-Kopie. Das Erzeugungs-Flag ist jedoch **nicht exportiert**
  (`rendering_device.cpp:9869`, auskommentiert), und der MultiMesh-Buffer wird ohne dieses Flag
  angelegt (`renderer_rd/storage_rd/mesh_storage.cpp:1638`). Nutzbar nur per Engine-Patch/Modul
  oder GDExtension mit eigenem Render-Pfad (RenderingDevice direkt, an MultiMesh vorbei).
- **Threading hilft dem Upload nicht.** `multimesh_set_buffer` wird über die `command_queue`
  serialisiert auf **einen** Server-Thread ausgeführt (`rendering_server_default.h:457` +
  `servers/server_wrap_mt_common.h:267`); die eigentliche Staging-`memcpy` in
  `_multimesh_set_buffer` (`mesh_storage.cpp:2154`) läuft seriell. `WorkerThreadPool`
  parallelisiert nur die **Daten-Erzeugung** (Füllen der `PackedFloat32Array`), nicht die Kopie.
- **Wenn** die Kopie eliminiert (Persistent-Pfad) oder über ~28,7 GB/s multithreaded würde, wandert
  die Grenze auf den **PCIe-Transfer**: ~22,4 GB/s (CPU→VRAM via BAR) bzw. ~28,7 GB/s (GPU-DMA =
  pciebench-h2d). Dann wäre **PCIe Gen4 das Limit**. Reines GDScript-Threading erreicht das nicht.
