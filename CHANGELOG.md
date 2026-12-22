# Changelog

Alle nennenswerten Änderungen an diesem Projekt werden in dieser Datei dokumentiert.

Das Format orientiert sich an [Keep a Changelog](https://keepachangelog.com/de/1.1.0/),
und das Projekt folgt [Semantic Versioning](https://semver.org/lang/de/).

## [Unreleased]

### Hinzugefügt
- Englische README (`README.md`); deutsche Fassung jetzt in `README.de.md`.

### Geplant
- Automatische Erkennung von GPU- und Root-Port-Adresse (z. B. aus `pciebench -j`).

## [0.1.0] - 2026-12-22

### Hinzugefügt
- **pciebench (CLI, C/Vulkan):** Bandbreitentests `h2d` (Host → GPU, Upload),
  `d2h` (GPU → Host, Readback), `bidir` (beide Richtungen gleichzeitig auf zwei Queues)
  und `rebar` (CPU liest/schreibt direkt über die BAR, Resizable BAR / SAM).
- pciebench: Datenintegritätsprüfung (Host → VRAM → Host), PCIe-Pfad aus sysfs im
  Leerlauf und unter Last, theoretische Link-Bandbreite und Effizienz, Zeitbasis über
  GPU-Timestamps mit Wanduhr-Fallback, Text- und JSON-Ausgabe (`-j`).
- **Godot-Benchmark:** prozedurale Wiese mit Upload der MultiMesh-Instanzdaten in jedem
  Frame, Upload-Stufen 64/128/256/512 MiB, Varianten A-naiv und A-optimiert
  (`MultiMesh.custom_aabb`).
- Godot: Link-Test mit Messpunkten (`--link-test`, `--lt-reset`, `--label`, `--lt-show`,
  `--lt-stages`), Verdikt je Stufe (PCIe-, CPU-Kopie-, Staging- oder Render-begrenzt),
  HTML-Vergleichsbericht mit Schwelle und Prognosen, pciebench als DMA-Referenz im
  gleichen Link-Zustand.

[Unreleased]: https://github.com/maeddesg/pcibench/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/maeddesg/pcibench/releases/tag/v0.1.0
