class_name KajmakVis extends Node
## Hides, while the game runs, the parts of a map the camera can't see.
##
## [KajmakMap] makes this node when [member KajmakMap.cull_with_vis] is on. The map's static
## meshes are split into cells; each frame the node finds the BSP leaf the camera is in, and
## when that leaf changes it shows only the cells its PVS (potentially visible set, from
## ericw-tools' vis) can see. Outside the map, with no camera, or when [member enabled] is off,
## every cell shows. It does nothing in the editor. [member debug_view] shows what it hides.
## Decals of entities in the group [constant DECAL_GROUP] are hidden the same way.

## The node group of entities that never move and whose [Decal]s vis may hide (set it as the
## entity class's node group in the FGD).
const DECAL_GROUP := "kajmak_vis_decals"

## Set false to show every cell (to compare).
@export var enabled: bool = true:
	set(value):
		enabled = value
		_refresh()
## Draw every cell see-through instead of hiding any: the cells the camera's leaf sees each in a
## colour of its own, the cells it hides in red.
@export var debug_view: bool = false:
	set(value):
		debug_view = value
		_refresh()
## Map units per Godot unit (the map settings' inverse scale factor).
@export var inverse_scale: float = 32.0
## The hull 0 BSP tree, in map units: per node its plane (normal x, y, z, distance).
@export var planes: PackedFloat32Array = PackedFloat32Array()
## Per node its front and back child: a node index, or -1 - leaf for a leaf.
@export var children: PackedInt32Array = PackedInt32Array()
## Per leaf where its visible cells start in [member leaf_cells]; one extra entry at the end.
@export var leaf_cells_start: PackedInt32Array = PackedInt32Array()
## The cells each leaf can see. A leaf whose list is [code][-1][/code] shows every cell (solid
## and sky leaves: the camera is outside the map).
@export var leaf_cells: PackedInt32Array = PackedInt32Array()
## The meshes, relative to this node, and the cell of each.
@export var meshes: Array[NodePath] = []
@export var mesh_cells: PackedInt32Array = PackedInt32Array()
## How many cells there are, the decals' included.
@export var cell_count: int = 0
## The decals hidden by vis, relative to this node, and the cell of each: decals that border the
## same leaves share a cell of their own, with no mesh in it.
@export var decals: Array[NodePath] = []
@export var decal_cells: PackedInt32Array = PackedInt32Array()
## The most decals that show from any one leaf, whichever way the camera looks (decals vis doesn't
## hide count everywhere), and the middle of that leaf in map units.
@export var most_decals: int = 0
@export var most_decals_at: Vector3 = Vector3.ZERO

var _nodes: Array[GeometryInstance3D] = []
var _decal_nodes: Array[Decal] = []
var _overrides: Array[Material] = []  # each mesh's own material_override, back when debug_view ends
var _debug_shown := false  # the debug materials are on the meshes
var _leaf: int = -2  # the leaf shown now; -2 = none yet
var _cell_materials: Dictionary = {}  # debug_view: cell -> its see-through material
var _hidden_material: StandardMaterial3D = null


func _ready() -> void:
	if Engine.is_editor_hint():  # made by the editor's build, the script still runs there
		set_process(false)
		return
	process_priority = 1000  # after the camera has moved this frame
	for path in meshes:
		var node := get_node_or_null(path) as GeometryInstance3D
		_nodes.append(node)
		_overrides.append(node.material_override if node else null)
	for path in decals:
		var decal := get_node_or_null(path) as Decal
		_decal_nodes.append(decal)
		if decal != null:  # then Godot shows the renderer's instance again
			decal.visibility_changed.connect(_refresh)
			decal.tree_entered.connect(_refresh)


# Show the leaf's cells again on the next frame.
func _refresh() -> void:
	_leaf = -2


func _process(_delta: float) -> void:
	var leaf := -1
	var camera := get_viewport().get_camera_3d()
	var map := get_parent() as Node3D
	if enabled and camera != null and map != null and not planes.is_empty():
		# Where the camera is drawn: with physics interpolation, between two physics ticks.
		leaf = leaf_at(to_map_units(map.to_local(camera.get_global_transform_interpolated().origin)))
	if leaf != _leaf:
		_leaf = leaf
		_show(leaf)


## Godot units in the map's space to map units (func_godot's axes: x forward, y left, z up).
func to_map_units(p: Vector3) -> Vector3:
	return Vector3(p.z, p.x, p.y) * inverse_scale


## The leaf a point (map units) is in.
func leaf_at(p: Vector3) -> int:
	var node := 0
	while node >= 0:
		var i := node * 4
		var d := planes[i] * p.x + planes[i + 1] * p.y + planes[i + 2] * p.z - planes[i + 3]
		node = children[node * 2 + (0 if d >= 0.0 else 1)]
	return -1 - node


## Per cell, 1 if [param leaf] can see it. Leaf -1 (outside the map) sees every cell.
func visible_cells(leaf: int) -> PackedByteArray:
	var seen := PackedByteArray()
	seen.resize(cell_count)
	if leaf < 0 or leaf + 1 >= leaf_cells_start.size():
		seen.fill(1)
		return seen
	for k in range(leaf_cells_start[leaf], leaf_cells_start[leaf + 1]):
		if leaf_cells[k] == -1:
			seen.fill(1)
			return seen
		seen[leaf_cells[k]] = 1
	return seen


func _show(leaf: int) -> void:
	var seen := visible_cells(leaf)
	for m in _nodes.size():
		var node := _nodes[m]
		if node == null:
			continue
		var cell := mesh_cells[m]
		node.visible = debug_view or seen[cell] == 1
		if not debug_view:
			if _debug_shown:
				node.material_override = _overrides[m]
		elif seen[cell] == 1:
			node.material_override = _cell_material(cell)
		else:
			if _hidden_material == null:
				_hidden_material = _see_through(Color(1.0, 0.1, 0.1, 0.12))
			node.material_override = _hidden_material
	_debug_shown = debug_view
	for d in _decal_nodes.size():
		var decal := _decal_nodes[d]
		if is_instance_valid(decal):
			# On the renderer's instance: the node's own visible stays the game's.
			RenderingServer.instance_set_visible(decal.get_instance(),
				(debug_view or seen[decal_cells[d]] == 1) and decal.is_visible_in_tree())


func _cell_material(cell: int) -> StandardMaterial3D:
	if not _cell_materials.has(cell):
		# Hues spread by the golden ratio, so neighbouring cells differ; no red, the hidden one's.
		var hue := 0.12 + fmod(cell * 0.618034, 1.0) * 0.76
		_cell_materials[cell] = _see_through(Color.from_hsv(hue, 0.55, 1.0, 0.3))
	return _cell_materials[cell]


static func _see_through(color: Color) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	material.albedo_color = color
	return material
