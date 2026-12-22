# pciebench

[English](README.md) · **Deutsch**

PCIe-Bandbreitentests für Linux, bestehend aus zwei Teilen:

1. **`pciebench`**: ein Vulkan-Kommandozeilentool in C. Es misst die maximale PCIe-Bandbreite zwischen System-RAM und VRAM, ähnlich dem *PCI Express Feature Test* von 3DMark.
2. **`godot/`**: ein Benchmark in Godot 4. Er misst praxisnah, wie viel dieser Bandbreite in einer echten Spiele-Engine ankommt. Dafür lädt jedes Frame Daten hoch, die die Szene tatsächlich rendert.

Zusammen beantworten beide die Frage: **Spürt ein Spiel die PCIe-Generation (Gen3/Gen4/Gen5), und ab wann?**

> Version 0.1.0 · Status: experimentell. Gemessen und entwickelt auf einem einzigen System (siehe [Testsystem](#testsystem)). Messungen auf anderer Hardware sind ausdrücklich willkommen.

## Motivation

Ausgangspunkt war eine einfache Frage: **Läuft meine Grafikkarte tatsächlich mit PCIe Gen5 oder nur mit Gen4?** Board, CPU und GPU unterstützen Gen5, die Karte hängt aber an einem Riser-Kabel, und kurz zuvor gab es ein BIOS-Update. Gesucht war ein Werkzeug, mit dem sich unter Linux eindeutig feststellen lässt, welche Link-Rate wirklich anliegt, auch unter Last. Damit lassen sich Fehler im BIOS oder am Riser-Kabel eingrenzen oder ausschließen.

Unter Linux gab es dafür kein Gegenstück zum PCIe-Test von 3DMark. Daraus entstand `pciebench`. Es zeigte prompt: Der Slot läuft nur mit **Gen4 statt Gen5** („downgraded"), auch unter Windows. Die Ursache (Riser-Kabel oder BIOS) wird noch eingegrenzt.

Danach stellte sich die zweite Frage: **Spielt das in der Praxis überhaupt eine Rolle?** Dafür entstand der Godot-Benchmark.

---

## Inhalt

- [Motivation](#motivation)
- [pciebench (CLI)](#pciebench-cli)
- [Godot-Benchmark](#godot-benchmark)
- [Ergebnisse](#ergebnisse)
- [Link-Rate für Tests absenken](#link-rate-für-tests-absenken)
- [Kompatibilität](#kompatibilität)
- [Grenzen](#grenzen)
- [Lizenz](#lizenz)

---

## pciebench (CLI)

### Was gemessen wird

| Test | Beschreibung |
|---|---|
| `h2d` | Host → GPU (Upload) per DMA (`vkCmdCopyBuffer`). Entspricht dem 3DMark-Wert. |
| `d2h` | GPU → Host (Readback) |
| `bidir` | Beide Richtungen gleichzeitig auf zwei Queues |
| `rebar` | CPU schreibt und liest direkt über die BAR ins VRAM (Resizable BAR / SAM) |

Zusätzlich:
- **Datenintegrität:** Vor der Messung wird ein Muster Host → VRAM → Host kopiert und verglichen.
- **PCIe-Pfad** vom Root Port bis zur GPU aus sysfs, einmal im Leerlauf und einmal unter Last. Die Link-Rate ist dynamisch, aussagekräftig ist nur der Wert unter Last.
- **Theoretische Link-Bandbreite** und Effizienz in %.
- **Zeitbasis:** GPU-Timestamps, falls verfügbar, sonst Wanduhr.
- **Ausgabe:** Text oder JSON (`-j`).

Einheit: GB/s = 10⁹ Byte/s, wie bei 3DMark.

### Build

```fish
sudo pacman -S --needed vulkan-headers vulkan-icd-loader base-devel
make
```

### Benutzung

```fish
./pciebench                    # alle Tests
./pciebench -t h2d             # nur Upload (3DMark-vergleichbar)
./pciebench -t h2d -d 15       # längere Messung
./pciebench -q compute         # Queue-Art erzwingen (auto|transfer|compute|graphics)
./pciebench -j                 # JSON-Ausgabe
./pciebench --list             # Vulkan-Geräte auflisten
./pciebench -h                 # alle Optionen
```

### Den PCIe-Pfad richtig lesen

Maßgeblich ist die **Root-Port-Zeile** (erster Eintrag im Pfad). AMD- und Intel-Arc-Karten haben einen internen PCIe-Switch. Die Link-Werte hinter diesem Switch sind virtuell und sagen über den Slot nichts aus. Steht unter Last `downgraded` bzw. eine niedrigere Rate als das Maximum, kommen typischerweise diese Ursachen in Frage:
- Riser-Kabel
- BIOS-Einstellung
- Sitz der Karte
- Signalqualität

---

## Godot-Benchmark

Der Benchmark rendert eine prozedurale Wiese mit bis zu ~6,7 Mio. Grashalmen. Deren Instanzdaten werden **in jedem Frame neu hochgeladen** (`MultiMesh.buffer`), so wie ein Spiel dynamische Daten streamt.

### Gemessen wird

- **`wall`:** hochgeladene Datenmenge × FPS. Das ist der entscheidende Wert.
- **Aufschlüsselung pro Frame:** CPU-Zeit für das Setzen des Puffers, GPU-Renderzeit, erwartete DMA-Zeit.
- **Upload-Stufen:** 64 / 128 / 256 / 512 MiB pro Frame.
- **Zwei Upload-Varianten:**
  - **A-naiv:** `MultiMesh.buffer` ohne feste Begrenzungsbox
  - **A-optimiert:** zusätzlich mit `MultiMesh.custom_aabb`
- **Mitprotokolliert:** PCIe-Link-Status (Root Port, bei AMD zusätzlich `pp_dpm_pcie`). Downgrades werden mit Zeit und Phase erfasst.
- **Referenz:** `pciebench` wird als Vergleichswert im selben Link-Zustand ausgeführt.
- **Verdikt pro Stufe:** PCIe-, CPU-Kopie-, Staging- oder Render-begrenzt.

### Voraussetzungen

- Godot 4.8 mit Renderer Forward+ (Vulkan)
- gebautes `pciebench` im Projektverzeichnis

### Benutzung

```fish
# Messpunkt bei aktueller Link-Rate aufnehmen (neue Vergleichstabelle)
godot --path godot -- --link-test --lt-reset --label=gen4

# weiteren Messpunkt anhängen, z. B. nach Änderung der Link-Rate
godot --path godot -- --link-test --label=gen3

# nur den Report neu erzeugen, ohne zu messen
godot --path godot -- --link-test --lt-show
```

Ergebnisse:
- `godot/results/linktest_points.json`: alle Messpunkte
- `godot/results/linktest_report.html`: Vergleichsbericht mit Verdikten, Schwelle und Prognosen

Details zum Aufbau, zu den Optionen und zum Messprinzip: [`godot/README.md`](godot/README.md).

---

## Ergebnisse

Gemessen auf dem [Testsystem](#testsystem), Upload-Variante **A-optimiert**. Alle Werte in GB/s.

### Referenz: pciebench (DMA)

| Link | h2d | CPU → VRAM (BAR) |
|---|---|---|
| Gen3 x16 | 14,39 | 11,34 |
| Gen4 x16 | 28,74 | 22,38 |

### Godot: Link-Rate × Zwischenpuffer (Staging)

| Link | Staging | 64 MiB | 128 MiB | 256 MiB | 512 MiB |
|---|---|---|---|---|---|
| Gen3 x16 | 640 MiB | 12,87 (PCIe) | – | – | – |
| Gen4 x16 | 640 MiB | 16,43 | 17,08 | 17,92 | 12,92 (Staging) |
| Gen4 x16 | 1536 MiB | – | – | 17,93 | 18,54 |
| Gen4 x16 | **128 MiB (Godot-Standard)** | 16,48 | 12,06 | 12,50 | 12,81 |

Ohne Vermerk ist die Stufe durch die CPU-Kopie begrenzt.

### Erkenntnisse

1. **`MultiMesh.custom_aabb` am Ressourcenobjekt setzen.** Ohne feste Begrenzungsbox berechnet Godot bei jedem `set_buffer` die AABB über alle Instanzen neu, auf einem Kern. Das bremst den Upload auf ~3 GB/s, mit `custom_aabb` sind es ~18 GB/s (**Faktor 6,5**). Wichtig: Die gleichnamige Eigenschaft an `MultiMeshInstance3D` reicht dafür nicht.

2. **Mit ausreichend großem Zwischenpuffer begrenzt die CPU-Kopie, nicht PCIe.** Godot kopiert Upload-Daten per `memcpy` auf einem Thread in einen Zwischenpuffer im Host-Speicher (~19 GB/s), danach überträgt die GPU sie per DMA. Bei Gen4 x16 hat die DMA-Übertragung (28,7 GB/s) Reserve. Gen5 würde in diesem Fall nichts bringen.

3. **Mit Godots Standard-Zwischenpuffer (128 MiB) hängt der Upload an der Link-Rate.** Bei Uploads über ~64 MiB pro Frame laufen Kopie und Übertragung nacheinander statt überlappend. Der Durchsatz folgt dann dem Modell `1 / (1/CPU-Kopie + 1/DMA)`: gerechnet 11,8 GB/s, gemessen 12,1–12,8 GB/s.
   **Abhilfe:** `rendering/rendering_device/staging_buffer/max_size_mb` auf mindestens das Doppelte des Uploads pro Frame setzen (bei 512 MiB: +43 %).

4. **Schwelle:** Zwischen Gen3 x16 und Gen4 x16 wechselt der Engpass vom PCIe-Link zur CPU-Kopie. Das gilt bei ausreichendem Zwischenpuffer.

### Prognose für Gen5 (nicht gemessen)

| Szenario | Gen4 gemessen | Gen5 erwartet |
|---|---|---|
| Optimiertes Projekt (Staging ≥ 2× Upload) | 17,9–18,5 | unverändert (CPU-Kopie bleibt das Limit) |
| Godot-Standard, Uploads > 64 MiB/Frame | 12,1–12,8 | ≈ 14,5 (+13 bis +20 %) |

Eine Gen5-Messung zur Überprüfung steht noch aus.

### Einordnung für Spiele

Pro Frame laden Spiele typischerweise deutlich weniger hoch, als hier getestet wird. Bei 60 FPS entsprechen 16 GB/s rund 280 MB pro Frame. Für eine Karte mit x16-Anbindung und ausreichend VRAM ist Gen4 in der Praxis also nicht der Engpass. Spürbar wird die PCIe-Rate vor allem in diesen Fällen:
- bei sehr großem Daten-Streaming
- bei Karten mit nur x8-Anbindung
- wenn das VRAM überläuft

### Testsystem

| Komponente | |
|---|---|
| Board / CPU | Minisforum BD790i, Ryzen 9 7945HX |
| GPU | AMD Radeon RX 9070 XT (RDNA4), am Riser-Kabel |
| RAM | 64 GB DDR5-5600 |
| OS | CachyOS, Kernel linux-cachyos |
| Treiber | Mesa 26.3 (RADV), Vulkan 1.4 |
| Engine | Godot 4.8 stable |

---

## Link-Rate für Tests absenken

Bei RDNA4 (SMU 14) lässt sich die PCIe-Stufe zur Laufzeit über `pp_dpm_pcie` nicht ändern. Für Vergleichsmessungen funktioniert der Kernel-Parameter `amdgpu.pcie_gen_cap`. Er wirkt nur beim Start.

| Ziel | Wert |
|---|---|
| bis Gen3 | `amdgpu.pcie_gen_cap=0x00070007` |
| nur Gen1 | `amdgpu.pcie_gen_cap=0x00010001` |

Vorgehen mit GRUB:
1. Backup von `/etc/default/grub` anlegen.
2. Den Wert an `GRUB_CMDLINE_LINUX_DEFAULT` anhängen.
3. `grub-mkconfig -o /boot/grub/grub.cfg` ausführen und neu starten.
4. Prüfen:
   ```fish
   cat /sys/module/amdgpu/parameters/pcie_gen_cap
   cat /sys/bus/pci/devices/0000:00:01.1/current_link_speed
   ```
   Die PCI-Adresse des Root Ports gilt für das Testsystem und muss angepasst werden.

**Nach den Messungen zurücksetzen**, sonst bleibt die Grafikkarte auch beim Spielen gedrosselt.

---

## Kompatibilität

| | Status |
|---|---|
| Linux, Vulkan ≥ 1.2 | erforderlich (sysfs für den PCIe-Pfad) |
| AMD (RADV) | getestet |
| NVIDIA (proprietär), Intel Arc (ANV) | sollte laufen, **ungetestet** |
| Integrierte GPUs | laufen, messen aber Speicherbandbreite statt PCIe (wird ausgewiesen) |
| Windows | nicht unterstützt |

Bekannte Unterschiede zwischen Treibern und GPUs:
- **Transfer-Queue:** RADV stellt standardmäßig keine reine Transfer-Queue-Familie bereit, kopiert wird dann über Compute-Queues. NVIDIA stellt eigene Kopier-Engines bereit.
- **`pp_dpm_pcie`:** gibt es nur bei amdgpu und ist optional.
- **ReBAR:** gilt als aktiv, wenn der CPU-sichtbare VRAM-Bereich mindestens 90 % des VRAM umfasst.

---

## Grenzen

- Ein Testsystem, eine GPU, ein Treiber.
- Ein Upload-Muster: MultiMesh-Instanzdaten aus einem Thread. Engines mit Uploads aus mehreren Threads oder Zero-Copy-Pfaden können andere Grenzen haben. Godots `DYNAMIC_PERSISTENT`-Pfad ohne Staging-Kopie ist in 4.8 aus GDScript nicht nutzbar (Details in [`godot/README.md`](godot/README.md)).
- Die gemessenen GPU-Renderzeiten umfassen nur die Draw-Passes, nicht die Upload-Übertragung.
- Bei Staging-Stalls liefert Godot unplausible Renderzeiten. Sie werden im Report markiert und fließen nicht ins Verdikt ein.

---

## Lizenz

GNU General Public License v3.0 oder später (GPL-3.0-or-later), siehe [`LICENSE`](LICENSE).
