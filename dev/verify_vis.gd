@tool
extends SceneTree
## Vis culling (cull_with_vis): ericw-tools' qbsp and vis, the static meshes split into cells.
##
## On two rooms joined by an L-shaped corridor (neither sees the other):
##   1. The build adds a KajmakVis node and splits the world into several cells.
##   2. Splitting keeps every triangle: as many as the build without vis.
##   3. From room A every mesh of room A shows and every mesh of room B's far side hides; and
##      the other way round.
##   4. Outside the map every mesh shows.
##   5. Each room's decals hide from the other room, a decal outside the group never does, and
##      KajmakVis.most_decals counts all four from the corridor's corner.
## Skipped (passes) when ericw-tools isn't found (Project Settings > kajmak/ericw_tools_path,
## or the KAJMAK_ERICW environment variable).
##
## Run:
##   godot --headless --path external/func_godot_test_project --script res://dev/verify_vis.gd

const MAP := "res://dev/maps/vis_rooms.map"
# Map units: a spot in each room at eye height, and the part of each room the other can't see.
# qbsp's leaf over the corridor runs on into room B (x 384..448), and the PVS works by leaf, so
# room A sees that strip of room B: only room B's east part (x 448..576, its own leaf) hides.
const ROOM_A := Vector3(128, 160, 64)
const ROOM_B := Vector3(528, 704, 64)
const DEEP_A := AABB(Vector3(0, 0, -16), Vector3(192, 192, 160))
const DEEP_B := AABB(Vector3(512, 512, -16), Vector3(128, 256, 160))


func _init() -> void:
	print("\n==== KAJMAK VIS ====")
	if KajmakVisBuilder.tools_dir().is_empty():
		print("ericw-tools not found: SKIP")
		quit(0)
		return
	var all_ok := true

	var plain := _build(false)
	var whole := _triangles(plain)
	plain.free()

	var map := _build(true)
	var vis: KajmakVis = map.get_node_or_null("KajmakVis")
	var built_ok := vis != null and vis.cell_count > 1 and vis.meshes.size() == vis.mesh_cells.size()
	all_ok = all_ok and built_ok
	print("built: KajmakVis %s, %d cells -> %s" % [vis != null, vis.cell_count if vis else 0,
		"PASS" if built_ok else "FAIL"])
	if not built_ok:
		print("RESULT: FAIL")
		quit(1)
		return

	var split := _triangles(map)
	var kept_ok := split == whole and whole > 0
	all_ok = all_ok and kept_ok
	print("triangles: %d whole, %d in cells -> %s" % [whole, split, "PASS" if kept_ok else "FAIL"])

	all_ok = _from(vis, ROOM_A, DEEP_A, DEEP_B, "room A") and all_ok
	all_ok = _from(vis, ROOM_B, DEEP_B, DEEP_A, "room B") and all_ok

	var outside := vis.visible_cells(vis.leaf_at(Vector3(-1000, -1000, 64)))
	var outside_ok := outside.count(1) == vis.cell_count
	all_ok = all_ok and outside_ok
	print("outside: %d of %d cells show -> %s" % [outside.count(1), vis.cell_count, "PASS" if outside_ok else "FAIL"])

	all_ok = _decals(vis) and all_ok

	map.free()
	print("RESULT: %s" % ("PASS" if all_ok else "FAIL"))
	print("====================\n")
	quit(0 if all_ok else 1)


# From a point, every mesh inside own shows and every mesh inside other hides.
func _from(vis: KajmakVis, eye: Vector3, own: AABB, other: AABB, label: String) -> bool:
	var seen := vis.visible_cells(vis.leaf_at(eye))
	var own_shown := 0
	var own_total := 0
	var other_hidden := 0
	var other_total := 0
	for m in vis.meshes.size():
		var node: MeshInstance3D = vis.get_node(vis.meshes[m])
		var centre := vis.to_map_units(node.mesh.get_aabb().get_center())
		var shown := seen[vis.mesh_cells[m]] == 1
		if own.has_point(centre):
			own_total += 1
			own_shown += int(shown)
		elif other.has_point(centre):
			other_total += 1
			other_hidden += int(not shown)
	var ok := own_total > 0 and other_total > 0 and own_shown == own_total and other_hidden == other_total
	print("from %s: own %d/%d shown, other %d/%d hidden -> %s" % [label, own_shown, own_total,
		other_hidden, other_total, "PASS" if ok else "FAIL"])
	return ok


# The map's info_decal entities (dev/decal_entity.gd): two in room A, one in room B's far side, one
# there outside the group. The corridor's corner sees into both rooms: all four can be in view.
func _decals(vis: KajmakVis) -> bool:
	var a := vis.visible_cells(vis.leaf_at(ROOM_A))
	var b := vis.visible_cells(vis.leaf_at(ROOM_B))
	var from_a := 0
	var from_b := 0
	for cell in vis.decal_cells:
		from_a += a[cell]
		from_b += b[cell]
	var ok := vis.decals.size() == 3 and from_a == 2 and from_b == 1 and vis.most_decals == 4
	print("decals: %d hidden by vis, %d seen from room A, %d from room B, at most %d at %s -> %s" % [
		vis.decals.size(), from_a, from_b, vis.most_decals, vis.most_decals_at, "PASS" if ok else "FAIL"])
	return ok


func _build(with_vis: bool) -> KajmakMap:
	var map := KajmakMap.new()
	map.local_map_file = MAP
	map.map_settings = _settings()
	map.cull_exterior_faces = true  # the map is sealed
	map.cull_with_vis = with_vis
	map.vis_cell_size = 256.0
	map.build()
	return map


# The default map settings, with info_player_start known: qbsp needs a point entity inside the
# map to tell the inside from the void, and the test project's FGD has none.
func _settings() -> FuncGodotMapSettings:
	var settings: FuncGodotMapSettings = load("res://addons/func_godot/func_godot_default_map_settings.tres").duplicate()
	var fgd: FuncGodotFGDFile = settings.entity_fgd.duplicate()
	var start := FuncGodotFGDPointClass.new()
	start.classname = "info_player_start"
	var definitions: Array[Resource] = fgd.entity_definitions.duplicate()
	definitions.append(start)
	for classname in ["info_decal", "info_decal_free"]:
		var decal := FuncGodotFGDPointClass.new()
		decal.classname = classname
		decal.node_class = "Node3D"
		decal.script_class = load("res://dev/decal_entity.gd")
		if classname == "info_decal":
			decal.node_groups = [KajmakVis.DECAL_GROUP]
		definitions.append(decal)
	fgd.entity_definitions = definitions
	settings.entity_fgd = fgd
	return settings


func _triangles(map: Node) -> int:
	var count := 0
	for node in map.find_children("*", "MeshInstance3D", true, false):
		var mesh: Mesh = node.mesh
		for s in mesh.get_surface_count():
			count += mesh.surface_get_arrays(s)[Mesh.ARRAY_INDEX].size() / 3
	return count
