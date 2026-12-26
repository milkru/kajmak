@tool
extends Node3D
## A point entity with a Decal on the floor under it, for verify_vis.gd.


func _func_godot_apply_properties(_properties: Dictionary) -> void:
	var decal := Decal.new()
	decal.size = Vector3(1, 0.25, 1)
	add_child(decal)
	decal.owner = owner
