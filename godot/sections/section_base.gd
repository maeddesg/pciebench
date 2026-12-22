# SPDX-License-Identifier: GPL-3.0-or-later
extends Node3D
class_name SectionBase
## Schnittstelle, die jeder Testabschnitt erfuellt. So koennen die Abschnitte 2-6
## spaeter ohne Aenderung am Runner eingehaengt werden.

func section_title() -> String:
	return "Abschnitt"

## Daten fuer eine Upload-Stufe vorab im RAM erzeugen (ausserhalb des Messfensters).
## progress_cb: Callable(float 0..1) oder leeres Callable().
## Rueckgabe: { "instance_count": int, "bytes": int, "gen_ms": float }
func build_stage_async(_stage_mib: int, _progress_cb: Callable) -> Dictionary:
	return {}

## Einen Frame hochladen (neuer Datensatz). Rueckgabe: CPU-Zeit fuers Setzen in ms.
func upload_frame() -> float:
	return 0.0

## Kontrollmessung: Daten genau einmal setzen, danach pro Frame NICHT erneut hochladen.
func hold_static() -> void:
	pass

func current_set_index() -> int:
	return 0

func free_stage() -> void:
	pass

func layout_ok() -> bool:
	return true
