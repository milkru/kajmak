@tool
class_name KajmakVisBuilder extends RefCounted
## The build side of [KajmakVis]: Quake's visibility from ericw-tools, and the map's static
## meshes split into cells.
##
## [method compile] runs ericw-tools' qbsp and vis on the .map and reads the hull 0 BSP tree and
## each leaf's PVS from the BSP they write. [method split] cuts a mesh into one mesh per cell
## (a cube of [member cell_size] map units; a face goes whole to the cell of its centre, so its
## lightmap has no seam) and notes
## the leaves each triangle borders: a cell is visible from a leaf whose PVS holds any of them.
## A triangle that borders no leaf faces solid or the void: no leaf inside the map sees it.
## [method attach] puts the cell meshes in the scene in place of the whole ones, with a
## [KajmakVis] node that shows and hides them while the game runs. Decals of entities in the group
## [constant KajmakVis.DECAL_GROUP] get cells too, by the leaves their boxes reach.

## The folder of ericw-tools' programs (qbsp, vis), as a project setting.
const SETTING_PATH := "kajmak/ericw_tools_path"
## The same, from an environment variable: it wins when it names a folder with the programs.
const ENV_PATH := "KAJMAK_ERICW"
## Godot's setting for how many decals (and lights of each kind) Forward+ draws in a view.
const DECAL_LIMIT := "rendering/limits/cluster_builder/max_clustered_elements"
## How many the Mobile renderer draws, whatever the setting (RenderForwardMobile::get_max_elements).
const MOBILE_DECAL_LIMIT := 256
## Where the compile writes its files.
const _WORK_DIR := "res://.godot/kajmak"

const _CONTENTS_SOLID := -2
const _CONTENTS_SKY := -6
## How far (map units) a triangle is moved out along its normal before it is located: it lies
## on a BSP plane, and its leaf is the one in front.
const _OFFSET := 0.125
const _EPSILON := 0.01

## The cell edge in map units.
var cell_size: float = 512.0
## Map units per Godot unit.
var inverse_scale: float = 32.0
## Why [method compile] failed.
var error: String = ""
## Per entity index, its cell meshes: [code][{cell, mesh}][/code].
var split_meshes: Dictionary = {}

var _map_path: String
var _planes := PackedFloat32Array()   # per node: normal x, y, z, distance (map units)
var _children := PackedInt32Array()   # per node: front, back; -1 - leaf for a leaf
var _leaf_solid := PackedByteArray()
var _leaf_middle := PackedVector3Array()  # per leaf, the middle of its bounds (map units)
var _leaf_pvs: Array[PackedByteArray] = []  # per leaf, bit i = leaf i + 1; empty = sees all
var _cells: Dictionary = {}           # Vector3i -> cell index
var _cell_leaves: Array[Dictionary] = []  # per cell: the leaves its triangles border
var _leaf_cells_start := PackedInt32Array()
var _leaf_cells := PackedInt32Array()


func _init(map_path: String, cell_size_units: float, inverse_scale_factor: float) -> void:
	_map_path = map_path
	cell_size = cell_size_units
	inverse_scale = inverse_scale_factor


## The folder of ericw-tools' qbsp and vis: [constant ENV_PATH] if it has them, else the project
## setting; "" when neither has them.
static func tools_dir() -> String:
	for setting: String in [OS.get_environment(ENV_PATH), String(ProjectSettings.get_setting(SETTING_PATH, ""))]:
		var dir := setting
		if dir.begins_with("res://") or dir.begins_with("user://"):
			dir = ProjectSettings.globalize_path(dir)
		if not dir.is_empty() and FileAccess.file_exists(_program(dir, "qbsp")) \
				and FileAccess.file_exists(_program(dir, "vis")):
			return dir
	return ""


static func _program(dir: String, name: String) -> String:
	return dir.path_join(name + (".exe" if OS.get_name() == "Windows" else ""))


#region COMPILE

## Run qbsp and vis on the map and read the BSP tree and the PVS. False (and [member error])
## when ericw-tools is missing, the map leaks, the BSP can't be read or [param cancelled]
## returns true (it is polled while the programs run).
func compile(cancelled: Callable) -> bool:
	var tools := tools_dir()
	if tools.is_empty():
		error = "ericw-tools not found (Project Settings > %s)" % SETTING_PATH
		return false
	var source := ProjectSettings.globalize_path(_map_path)
	if not FileAccess.file_exists(source):
		error = "no .map file at %s" % source
		return false
	# A folder of its own, so two builds of one map don't share files; gone when done.
	var work := ProjectSettings.globalize_path(_WORK_DIR).path_join("%s_%d_%d" % [
		_map_path.get_file().get_basename(), OS.get_process_id(), Time.get_ticks_usec()])
	DirAccess.make_dir_recursive_absolute(work)
	var base := work.path_join(_map_path.get_file().get_basename())
	var ok := DirAccess.copy_absolute(source, base + ".map") == OK
	if not ok:
		error = "can't copy the map to %s" % work
	# -notex: no WADs needed; -leaktest: a leak fails, as vis needs a sealed map.
	ok = ok and _run(_program(tools, "qbsp"), ["-bsp2", "-notex", "-leaktest", "-quiet", base + ".map", base + ".bsp"],
		base + ".log", cancelled)
	ok = ok and _run(_program(tools, "vis"), ["-quiet", base + ".bsp"], base + "-vis.log", cancelled)
	ok = ok and _read_bsp(FileAccess.get_file_as_bytes(base + ".bsp"))
	for file in DirAccess.get_files_at(work):
		DirAccess.remove_absolute(work.path_join(file))
	DirAccess.remove_absolute(work)
	return ok


# Run a program and wait, polling cancelled; on failure the end of its log goes to error.
func _run(program: String, args: PackedStringArray, log_path: String, cancelled: Callable) -> bool:
	var pid := OS.create_process(program, args)
	if pid <= 0:
		error = "can't start %s" % program
		return false
	while OS.is_process_running(pid):
		if cancelled.call():
			OS.kill(pid)
			error = "cancelled"
			return false
		OS.delay_msec(20)
	var code := OS.get_process_exit_code(pid)
	if code == 0:
		return true
	var text := FileAccess.get_file_as_string(log_path).strip_edges()
	error = "%s failed (%d): %s" % [program.get_file(), code, text.right(600)]
	return false


# BSP2: magic, then 15 lumps (offset, length). Lumps used: planes 1, visibility 4, nodes 5,
# leafs 10, models 14.
func _read_bsp(bsp: PackedByteArray) -> bool:
	if bsp.size() < 124 or bsp.slice(0, 4).get_string_from_ascii() != "BSP2":
		error = "the compiled file is not a BSP2"
		return false
	var lump := func(i: int) -> Vector2i:
		return Vector2i(bsp.decode_s32(4 + i * 8), bsp.decode_s32(8 + i * 8))
	var models: Vector2i = lump.call(14)
	if models.y < 64 or bsp.decode_s32(models.x + 36) != 0:
		error = "the BSP's world model does not start at node 0"
		return false
	var visleafs := bsp.decode_s32(models.x + 52)

	var planes: Vector2i = lump.call(1)
	var nodes: Vector2i = lump.call(5)
	var node_count := nodes.y / 44
	_planes.resize(node_count * 4)
	_children.resize(node_count * 2)
	for n in node_count:
		var at := nodes.x + n * 44
		var plane := planes.x + bsp.decode_s32(at) * 20
		for k in 4:
			_planes[n * 4 + k] = bsp.decode_float(plane + k * 4)
		_children[n * 2] = bsp.decode_s32(at + 4)
		_children[n * 2 + 1] = bsp.decode_s32(at + 8)

	var vis_lump: Vector2i = lump.call(4)
	var vis := bsp.slice(vis_lump.x, vis_lump.x + vis_lump.y)
	var leafs: Vector2i = lump.call(10)
	var leaf_count := leafs.y / 44
	var row := (visleafs + 7) / 8
	_leaf_solid.resize(leaf_count)
	_leaf_pvs.resize(leaf_count)
	_leaf_middle.resize(leaf_count)
	for l in leaf_count:
		var at := leafs.x + l * 44
		var contents := bsp.decode_s32(at)
		var visofs := bsp.decode_s32(at + 4)
		var middle := Vector3.ZERO  # of its bounds: the least x, y, z, then the greatest
		for k in 3:
			middle[k] = (bsp.decode_float(at + 8 + k * 4) + bsp.decode_float(at + 20 + k * 4)) / 2.0
		_leaf_middle[l] = middle
		_leaf_solid[l] = 1 if contents == _CONTENTS_SOLID else 0
		# Solid and sky leaves are outside the map: they keep no PVS, so every cell shows.
		if l > 0 and contents != _CONTENTS_SOLID and contents != _CONTENTS_SKY and visofs >= 0 and not vis.is_empty():
			_leaf_pvs[l] = _decompress(vis, visofs, row)
	if vis.is_empty():
		error = "vis wrote no visibility"
		return false
	return true


# Quake's run-length coding: a zero byte is followed by how many zero bytes it stands for.
static func _decompress(vis: PackedByteArray, at: int, row: int) -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(row)
	var i := 0
	while i < row and at < vis.size():
		var b := vis[at]
		at += 1
		if b != 0:
			out[i] = b
			i += 1
		elif at < vis.size():
			i += vis[at]
			at += 1
		else:
			break
	return out

#endregion

#region CELLS

## Godot units in the map's space to map units.
func _map_units(p: Vector3) -> Vector3:
	return Vector3(p.z, p.x, p.y) * inverse_scale


## Cut [param mesh] (an entity's, placed at [param offset] in the map) into one mesh per cell,
## kept in [member split_meshes] under [param entity_index].
func split(entity_index: int, mesh: ArrayMesh, offset: Vector3) -> void:
	var parts: Dictionary = {}  # cell -> Array of [arrays, material, name]
	for s in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(s)
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
		var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
		var by_cell: Dictionary = {}  # cell -> PackedInt32Array of triangle starts
		var faces := _faces(indices, verts.size())
		var face_bounds: Dictionary = {}  # face -> AABB (map units)
		for t in range(0, indices.size(), 3):
			for k in 3:
				var p := _map_units(verts[indices[t + k]] + offset)
				var face := faces[t / 3]
				face_bounds[face] = face_bounds[face].expand(p) if face_bounds.has(face) else AABB(p, Vector3.ZERO)
		for t in range(0, indices.size(), 3):
			var a := _map_units(verts[indices[t]] + offset)
			var b := _map_units(verts[indices[t + 1]] + offset)
			var c := _map_units(verts[indices[t + 2]] + offset)
			var cell := _cell(face_bounds[faces[t / 3]].get_center())
			var out := _map_units(normals[indices[t]]).normalized() * _OFFSET
			var leaves: Dictionary = {}
			_touched_leaves(PackedVector3Array([a + out, b + out, c + out]), 0, leaves)
			_cell_leaves[cell].merge(leaves)
			if not by_cell.has(cell):
				by_cell[cell] = PackedInt32Array()
			by_cell[cell].append(t)
		for cell in by_cell:
			if not parts.has(cell):
				parts[cell] = []
			parts[cell].append([_pick(arrays, by_cell[cell]), mesh.surface_get_material(s), mesh.surface_get_name(s)])
	var result: Array = []
	var cells := parts.keys()
	cells.sort()
	for cell in cells:
		var part := ArrayMesh.new()
		for surface in parts[cell]:
			part.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, surface[0])
			var i := part.get_surface_count() - 1
			part.surface_set_material(i, surface[1])
			part.surface_set_name(i, surface[2])
		result.append({"cell": cell, "mesh": part})
	split_meshes[entity_index] = result


# Per triangle its face: func_godot gives each face vertices of its own, so the triangles that
# share vertices are one face.
static func _faces(indices: PackedInt32Array, vertex_count: int) -> PackedInt32Array:
	var root: Array[int] = []  # an Array, not a packed one: _root changes it in place
	root.resize(vertex_count)
	for v in vertex_count:
		root[v] = v
	for t in range(0, indices.size(), 3):
		var a := _root(root, indices[t])
		root[_root(root, indices[t + 1])] = a
		root[_root(root, indices[t + 2])] = a
	var faces := PackedInt32Array()
	faces.resize(indices.size() / 3)
	for t in faces.size():
		faces[t] = _root(root, indices[t * 3])
	return faces


static func _root(root: Array[int], v: int) -> int:
	while root[v] != v:
		root[v] = root[root[v]]
		v = root[v]
	return v


func _cell(p: Vector3) -> int:
	var key := Vector3i((p / cell_size).floor())
	if not _cells.has(key):
		_cells[key] = _cells.size()
		_cell_leaves.append({})
	return _cells[key]


# The surface arrays of the given triangles only, their vertices renumbered.
static func _pick(arrays: Array, triangles: PackedInt32Array) -> Array:
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	var remap: Dictionary = {}
	var order := PackedInt32Array()
	var new_indices := PackedInt32Array()
	for t in triangles:
		for k in 3:
			var v := indices[t + k]
			if not remap.has(v):
				remap[v] = order.size()
				order.append(v)
			new_indices.append(remap[v])
	var out := []
	out.resize(Mesh.ARRAY_MAX)
	for kind in Mesh.ARRAY_MAX:
		var data = arrays[kind]
		if data == null or kind == Mesh.ARRAY_INDEX:
			continue
		var per := 4 if kind == Mesh.ARRAY_TANGENT else 1
		var picked = data.duplicate()
		picked.resize(order.size() * per)
		for i in order.size():
			for k in per:
				picked[i * per + k] = data[order[i] * per + k]
		out[kind] = picked
	out[Mesh.ARRAY_INDEX] = new_indices
	return out


# The non-solid leaves a convex polygon, or a box by its corners, touches (map units), pushed down
# the tree from node. A polygon is cut at the planes it crosses. A box is not (cut false), so it may
# count a leaf just past its edge: that hides less, never more.
func _touched_leaves(poly: PackedVector3Array, node: int, out: Dictionary, cut := true) -> void:
	while node >= 0:
		var i := node * 4
		var normal := Vector3(_planes[i], _planes[i + 1], _planes[i + 2])
		var dist := _planes[i + 3]
		var front := false
		var back := false
		for p in poly:
			var d := normal.dot(p) - dist
			front = front or d > _EPSILON
			back = back or d < -_EPSILON
		if front and back:
			_touched_leaves(_clip(poly, normal, dist) if cut else poly, _children[node * 2], out, cut)
			if cut:
				poly = _clip(poly, -normal, -dist)
			node = _children[node * 2 + 1]
		else:
			node = _children[node * 2 + (1 if back else 0)]
	var leaf := -1 - node
	if _leaf_solid[leaf] == 0:
		out[leaf] = true


# The part of a convex polygon in front of a plane.
static func _clip(poly: PackedVector3Array, normal: Vector3, dist: float) -> PackedVector3Array:
	var out := PackedVector3Array()
	for i in poly.size():
		var p := poly[i]
		var q := poly[(i + 1) % poly.size()]
		var dp := normal.dot(p) - dist
		var dq := normal.dot(q) - dist
		if dp >= 0.0:
			out.append(p)
		if (dp >= 0.0) != (dq >= 0.0):
			out.append(p.lerp(q, dp / (dp - dq)))
	return out


## Per leaf, the cells it sees: a cell is seen when the leaf's PVS holds a leaf the cell's
## triangles border. [method attach] calls it, after every [method split] and the decals.
func _finish() -> void:
	var leaf_count := _leaf_solid.size()
	var leaf_to_cells: Array[PackedInt32Array] = []
	leaf_to_cells.resize(leaf_count)
	for cell in _cell_leaves.size():
		for leaf in _cell_leaves[cell]:
			leaf_to_cells[leaf].append(cell)
	_leaf_cells_start.resize(leaf_count + 1)
	_leaf_cells = PackedInt32Array()
	var seen := PackedByteArray()
	seen.resize(_cell_leaves.size())
	for leaf in leaf_count:
		_leaf_cells_start[leaf] = _leaf_cells.size()
		var pvs := _leaf_pvs[leaf]
		if pvs.is_empty():
			_leaf_cells.append(-1)  # outside the map, or no PVS: show every cell
			continue
		seen.fill(0)
		for cell in leaf_to_cells[leaf]:
			seen[cell] = 1
		for byte in pvs.size():
			var bits := pvs[byte]
			if bits == 0:
				continue
			for bit in 8:
				if bits & (1 << bit):
					var seen_leaf := byte * 8 + bit + 1
					if seen_leaf < leaf_count:
						for cell in leaf_to_cells[seen_leaf]:
							seen[cell] = 1
		for cell in seen.size():
			if seen[cell] == 1:
				_leaf_cells.append(cell)
	_leaf_cells_start[leaf_count] = _leaf_cells.size()


# Give vis the Decals under map whose entity is in the group KajmakVis.DECAL_GROUP, with a new cell
# for each set of leaves they reach. Returns how many others there are, which always show. Call
# before _finish.
func _add_decals(map: Node, vis: KajmakVis) -> int:
	var always := 0
	var paths: Array[NodePath] = []
	var cells := PackedInt32Array()
	var by_leaves: Dictionary = {}  # sorted leaves -> cell
	for decal: Decal in map.find_children("*", "Decal", true, false):
		# To the map's space by hand: a headless build's map is not in the tree.
		var xf := Transform3D.IDENTITY
		var hides := false
		var node: Node = decal
		while node != map:
			if node is Node3D:
				xf = node.transform * xf
			hides = hides or node.is_in_group(KajmakVis.DECAL_GROUP)
			node = node.get_parent()
		if not hides:
			always += 1
			continue
		var box := decal.get_aabb()
		var corners := PackedVector3Array()
		for k in 8:
			corners.append(_map_units(xf * box.get_endpoint(k)))
		var leaves: Dictionary = {}
		_touched_leaves(corners, 0, leaves, false)
		var key := leaves.keys()
		key.sort()
		if not by_leaves.has(key):
			by_leaves[key] = _cell_leaves.size()
			_cell_leaves.append(leaves)
		paths.append(vis.get_path_to(decal))
		cells.append(by_leaves[key])
	vis.decals = paths
	vis.decal_cells = cells
	return always


# Find the leaf that shows the most decals (vis.most_decals), and warn when Godot can't draw them.
# always: how many decals show from everywhere.
func _count_decals(vis: KajmakVis, always: int) -> void:
	var per_cell := PackedInt32Array()
	per_cell.resize(_cell_leaves.size())
	for cell in vis.decal_cells:
		per_cell[cell] += 1
	vis.most_decals = always
	for leaf in _leaf_pvs.size():
		if _leaf_pvs[leaf].is_empty():
			continue
		var count := always
		for k in range(_leaf_cells_start[leaf], _leaf_cells_start[leaf + 1]):
			count += per_cell[_leaf_cells[k]]
		if count > vis.most_decals:
			vis.most_decals = count
			vis.most_decals_at = _leaf_middle[leaf]
	var mobile: bool = ProjectSettings.get_setting("rendering/renderer/rendering_method", "") == "mobile"
	var limit := MOBILE_DECAL_LIMIT if mobile else int(ProjectSettings.get_setting(DECAL_LIMIT, 512))
	if vis.most_decals > limit:
		push_warning("kajmak: up to %d decals can be in view near %s (map units); Godot draws %d and drops the rest (%s)"
			% [vis.most_decals, vis.most_decals_at.round(), limit,
			"the Mobile renderer's fixed limit" if mobile else "Project Settings > " + DECAL_LIMIT])


## Put the cell meshes in the scene in place of each split entity's whole mesh, and add the
## [KajmakVis] node to [param map]. [param entities] are the build's entity data.
func attach(map: Node, entities: Array) -> void:
	var vis := KajmakVis.new()
	vis.name = "KajmakVis"
	map.add_child(vis)
	vis.owner = map.owner if map.owner != null else map
	var always := _add_decals(map, vis)
	_finish()
	vis.inverse_scale = inverse_scale
	vis.planes = _planes
	vis.children = _children
	vis.leaf_cells_start = _leaf_cells_start
	vis.leaf_cells = _leaf_cells
	vis.cell_count = _cell_leaves.size()
	_count_decals(vis, always)
	var meshes: Array[NodePath] = []
	var mesh_cells := PackedInt32Array()
	for entity_index in split_meshes:
		var whole: MeshInstance3D = entities[entity_index].mesh_instance
		if whole == null:
			continue
		var parent := whole.get_parent()
		for part in split_meshes[entity_index]:
			# A copy keeps what the entity's script set on its mesh (metadata, shader parameters).
			var piece: MeshInstance3D = whole.duplicate()
			piece.name = "%s_cell_%d" % [whole.name, part["cell"]]
			piece.mesh = part["mesh"]
			parent.add_child(piece)
			piece.owner = whole.owner
			meshes.append(vis.get_path_to(piece))
			mesh_cells.append(part["cell"])
		parent.remove_child(whole)
		whole.free()
		entities[entity_index].mesh_instance = null
	vis.meshes = meshes
	vis.mesh_cells = mesh_cells

#endregion
