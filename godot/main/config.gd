# SPDX-License-Identifier: GPL-3.0-or-later
extends Node
## Zentrale Konstanten & Pfade (Autoload "Config").
## Entscheidung 1: Pfade (pciebench, sysfs-BDFs) hier gebuendelt.

# --- Pfade ---
# pciebench-Binary liegt im Projektwurzelverzeichnis (eine Ebene ueber dem Godot-Projekt).
# Aufloesung relativ zu res:// -> siehe pciebench_path(). Kein absoluter Pfad noetig.
const RESULTS_DIR := "res://results"
const SCREENSHOT_DIR := "res://screenshots"

# sysfs: nur Root Port (Slot-Link) + GPU-Endpunkt. Interner Switch (01:00.0/02:00.0)
# wird bewusst NICHT ausgewertet (laut pciebench-README nicht aussagekraeftig).
const SYSFS_PCI := "/sys/bus/pci/devices/"
const ROOT_PORT_BDF := "0000:00:01.1"   # systemspezifisch, anpassen
const GPU_BDF := "0000:03:00.0"         # systemspezifisch, anpassen

# --- Messung ---
# MultiMesh 3D + Farbe + Custom-Data = 12 + 4 + 4 = 20 floats a 4 Byte = 80 Byte/Instanz.
const FLOATS_PER_INSTANCE := 20
const BYTES_PER_INSTANCE := 80
const MIB := 1024 * 1024
# Bandbreite in GB/s = 10^9 Byte/s, identisch zur pciebench-Konvention.
const GB := 1000.0 * 1000.0 * 1000.0

# Laufzeit-Parameter (per CLI anpassbar)
var stages: Array = [64, 128, 256, 512]   # MiB pro Frame
var data_sets := 3                        # vorab erzeugte Saetze, pro Frame rotierend
var warmup_s := 1.5
var measure_s := 4.0
var run_reference := true                 # am Ende ./pciebench -t h2d -j
var screenshot_mode := false
var quick := false
var auto_quit := false
var diag := false
var link_test := false
var lt_auto := false
var lt_label := ""                        # optionaler Name fuer den Messpunkt (--label=...)
var lt_reset := false                     # Vergleichsdatei leeren (--lt-reset)
var lt_show := false                      # nur Tabelle anzeigen, nicht messen (--lt-show)
var lt_stages: Array = []                  # nur diese Stufen im Link-Test (--lt-stages=256,512)

## Pfad zur pciebench-Binary, relativ zum Godot-Projekt aufgeloest (portabel, kein absoluter Pfad).
func pciebench_path() -> String:
	return ProjectSettings.globalize_path("res://../pciebench")

func root_port_path(leaf: String) -> String:
	return SYSFS_PCI + ROOT_PORT_BDF + "/" + leaf

func gpu_path(leaf: String) -> String:
	return SYSFS_PCI + GPU_BDF + "/" + leaf

## Theoretische Link-Bandbreite pro Richtung in GB/s (10^9). 128b/130b ab Gen3, sonst 8b/10b.
func theoretical_link_gbs(speed_gts: float, width: int) -> float:
	if speed_gts <= 0.0 or width <= 0:
		return 0.0
	var eff := 0.98462 if speed_gts >= 8.0 else 0.8
	return speed_gts * float(width) * eff / 8.0

# Schwelle: ab diesem Anteil der pciebench-h2d-Bandbreite gilt der Upload als linkgebunden.
const PCIE_BOUND_FRACTION := 0.80

## GPU-Typ (entspricht VkPhysicalDeviceType). Fuer die Portabilitaet: bei integrierter
## GPU gibt es keinen dedizierten PCIe-Link, die Messung = Speicherbandbreite (UMA).
func gpu_device_type() -> int:
	return RenderingServer.get_video_adapter_type()

func gpu_is_discrete() -> bool:
	return gpu_device_type() == RenderingDevice.DEVICE_TYPE_DISCRETE_GPU

func gpu_type_label() -> String:
	match gpu_device_type():
		RenderingDevice.DEVICE_TYPE_INTEGRATED_GPU:
			return "integrierte GPU"
		RenderingDevice.DEVICE_TYPE_DISCRETE_GPU:
			return "dedizierte GPU"
		RenderingDevice.DEVICE_TYPE_VIRTUAL_GPU:
			return "virtuelle GPU"
		RenderingDevice.DEVICE_TYPE_CPU:
			return "CPU (Software-Rasterizer)"
		_:
			return "unbekannt"

## Hinweistext, wenn kein dedizierter PCIe-Link vorliegt (iGPU/virtuell/CPU).
func no_pcie_note() -> String:
	return "%s erkannt — kein dedizierter PCIe-Link; Messung = Speicherbandbreite (UMA), nicht PCIe." % gpu_type_label()

## Leitet den begrenzenden Faktor eines Messpunkts aus den Messwerten ab.
##   wall_gbs:       gemessene Godot-Wandbandbreite (N*FPS) des optimierten Modus
##   pcie_h2d_gbs:   pciebench h2d GB/s im GLEICHEN Link-Zustand
##   set_ms:         set_buffer CPU-Median (ms, reine Staging-Kopie)
##   render_gpu_ms:  GPU-Zeit der Draw-Passes (ms; ohne Upload-Transfer)
## Regel: wall >= 80 % von pciebench-h2d -> PCIe-begrenzt (Godot spuert den Link).
## Sonst begrenzt die dominante Framekomponente: Render (GPU) oder CPU-Kopie (Staging).
func upload_verdict(wall_gbs: float, pcie_h2d_gbs: float, set_ms: float, render_gpu_ms: float) -> Dictionary:
	if pcie_h2d_gbs <= 0.0:
		return {"verdict": "unklar (keine pciebench-Referenz)", "code": "unklar", "ratio": 0.0}
	var ratio := wall_gbs / pcie_h2d_gbs
	if ratio >= PCIE_BOUND_FRACTION:
		return {"verdict": "PCIe-begrenzt", "code": "pcie", "ratio": ratio}
	if render_gpu_ms > set_ms:
		return {"verdict": "Render-begrenzt", "code": "render", "ratio": ratio}
	return {"verdict": "CPU-Kopie-begrenzt", "code": "cpu", "ratio": ratio}

func apply_cli() -> void:
	for a in OS.get_cmdline_user_args():
		if a == "--screenshot":
			screenshot_mode = true
		elif a == "--quick":
			quick = true
		elif a == "--no-reference":
			run_reference = false
		elif a == "--auto-quit":
			auto_quit = true
		elif a == "--diag":
			diag = true
		elif a == "--link-test":
			link_test = true
		elif a == "--lt-auto":
			lt_auto = true
		elif a == "--lt-reset":
			lt_reset = true
		elif a == "--lt-show":
			lt_show = true
		elif a.begins_with("--lt-stages="):
			lt_stages.clear()
			for tok in a.substr("--lt-stages=".length()).split(","):
				if tok.strip_edges().is_valid_int():
					lt_stages.append(tok.strip_edges().to_int())
		elif a.begins_with("--label="):
			lt_label = a.substr("--label=".length()).strip_edges()
	if quick:
		# schneller Validierungslauf: kleinere Saetze, kuerzere Fenster, ohne 512 MiB.
		data_sets = 2
		warmup_s = 0.8
		measure_s = 2.0
		stages = [64, 128, 256]
