extends SceneTree

var _failed := false
const SPECULAR_EXTENSION := "KHR_materials_specular"
const SPECULAR_META := "cannonball_specular_response"


func _init() -> void:
	var args := OS.get_cmdline_user_args()
	var vehicle := "hero-gt"
	if args.size() == 4 and args[2] == "--vehicle":
		vehicle = args[3]
	elif args.size() != 2:
		push_error("Usage: -- INPUT_SCENE OUTPUT_SCENE [--vehicle hero-gt|endurance-sedan]")
		quit(2)
		return
	if vehicle not in ["hero-gt", "endurance-sedan"]:
		push_error("Unknown vehicle normalization contract: " + vehicle)
		quit(2)
		return
	var specular_plan := _screen_specular_plan(args[0]) if vehicle == "endurance-sedan" else {}
	var shared_plan := shared_static_plan(args[0]) if vehicle == "endurance-sedan" else {"members": {}, "errors": []}
	if not shared_plan.errors.is_empty():
		push_error(str(shared_plan.errors))
		_failed = true
	if _failed:
		quit(1)
		return
	var source := load(args[0]) as PackedScene
	if source == null:
		push_error("Could not load %s" % args[0])
		quit(1)
		return
	var instance := source.instantiate()
	var shared_check := shared_static_observe(instance, shared_plan, true)
	if not shared_check.errors.is_empty():
		push_error(str(shared_check.errors))
		instance.free()
		quit(1)
		return
	if vehicle == "endurance-sedan":
		_bind_screen_specular(instance, specular_plan)
		if _failed:
			instance.free()
			quit(1)
			return
	_assign_owner(instance, instance)
	var packed := PackedScene.new()
	var pack_error := packed.pack(instance)
	if pack_error != OK:
		push_error("Could not pack normalized scene: %s" % error_string(pack_error))
		quit(1)
		return
	var save_error := ResourceSaver.save(packed, args[1])
	if save_error != OK:
		push_error("Could not save normalized scene: %s" % error_string(save_error))
		quit(1)
		return
	var text := FileAccess.get_file_as_string(args[1])
	if vehicle == "endurance-sedan" and not specular_plan.occurrences.is_empty():
		text = _preserve_screen_specular_precision(text, specular_plan)
		if _failed:
			instance.free()
			quit(1)
			return
	var unique_ids := RegEx.new()
	var regex_error := unique_ids.compile(" unique_id=\\d+")
	if regex_error != OK:
		push_error("Could not compile unique-ID normalizer")
		quit(1)
		return
	text = unique_ids.sub(text, "", true)
	if vehicle == "hero-gt":
		text = _redirect_extracted_textures(text)
	else:
		# Original sedan textures stay beside the vehicle. Import-cache UIDs
		# belong to this staging project, so detach portable paths only.
		text = _strip_texture_uids(text)
	text = _detach_textures(text, args[1].get_basename() + ".textures.json", vehicle)
	if _failed:
		instance.free()
		quit(1)
		return
	var normalized := FileAccess.open(args[1], FileAccess.WRITE)
	if normalized == null:
		push_error("Could not rewrite normalized scene")
		quit(1)
		return
	normalized.store_string(text)
	normalized.close()
	var reloaded := ResourceLoader.load(args[1], "PackedScene", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
	if reloaded == null:
		push_error("Could not reopen normalized scene")
		instance.free()
		quit(1)
		return
	var reopened := reloaded.instantiate()
	var reopened_shared := shared_static_observe(reopened, shared_plan, false, "detached")
	reopened.free()
	if not reopened_shared.errors.is_empty():
		push_error(str(reopened_shared.errors))
		instance.free()
		quit(1)
		return
	instance.free()
	print("CANNONBALL_PACKED_GLTF_OK output=%s" % args[1])
	quit(0)


static func _shared_failure(message: String) -> Dictionary:
	return {"members": {}, "errors": ["SHARED_STATIC_LOD: " + message]}


static func _shared_index(value: Variant, length: int) -> bool:
	return typeof(value) in [TYPE_INT, TYPE_FLOAT] and is_finite(float(value)) and float(value) >= 0.0 and float(value) < length and float(value) == int(value)


static func _shared_levels(value: Variant) -> bool:
	return value is Array and value.size() == 2 and typeof(value[0]) in [TYPE_INT, TYPE_FLOAT] and typeof(value[1]) in [TYPE_INT, TYPE_FLOAT] and value[0] == 1 and value[1] == 2


static func shared_static_plan(path: String) -> Dictionary:
	# Read the delivered GLB each time. Saved adapter metadata is not authority.
	var bytes := FileAccess.get_file_as_bytes(path)
	if bytes.size() < 20 or bytes.decode_u32(0) != 0x46546c67 or bytes.decode_u32(4) != 2 or bytes.decode_u32(8) != bytes.size() or bytes.decode_u32(16) != 0x4e4f534a:
		return _shared_failure("invalid GLB header")
	var json_size := bytes.decode_u32(12)
	if json_size > bytes.size() - 20:
		return _shared_failure("invalid GLB JSON length")
	var document: Variant = JSON.parse_string(bytes.slice(20, 20 + json_size).get_string_from_utf8())
	if not document is Dictionary or not document.get("nodes") is Array:
		return _shared_failure("invalid GLB node inventory")
	var nodes: Array = document.nodes
	var parents := {}
	var names := {}
	for index in nodes.size():
		var node: Variant = nodes[index]
		if not node is Dictionary or not node.get("extras", {}) is Dictionary or not node.get("children", []) is Array:
			return _shared_failure("malformed source node")
		var name: String = str(node.get("name", ""))
		names[name] = int(names.get(name, 0)) + 1
		for child in node.get("children", []):
			if not _shared_index(child, nodes.size()) or parents.has(int(child)):
				return _shared_failure("ambiguous source parent")
			parents[int(child)] = index
	var members := {}
	for index in nodes.size():
		var node: Dictionary = nodes[index]
		var extras: Dictionary = node.get("extras", {})
		if node.has("shared_lod_levels") or extras.has("metadata/shared_lod_levels"):
			return _shared_failure("reserved direct source metadata")
		if not extras.has("shared_lod_levels"):
			continue
		var name: String = str(node.get("name", ""))
		if not _shared_levels(extras.shared_lod_levels) or not name.begins_with("LOD1_Batch_") or not name.ends_with("_Visual_LOD1_Material_Paint_BoundaryRemainder") or names[name] != 1 or not parents.has(index) or nodes[parents[index]].get("name") != "AssetRoot" or names.get("AssetRoot") != 1 or typeof(extras.get("lod_index")) not in [TYPE_INT, TYPE_FLOAT] or extras.lod_index != 1:
			return _shared_failure("invalid shared levels, identity or static parent")
		if node.has("skin") or node.has("weights") or not node.get("children", []).is_empty():
			return _shared_failure("shared geometry must be a leaf static mesh")
		var seen := {}
		var ancestor: int = index
		while ancestor >= 0:
			if seen.has(ancestor):
				return _shared_failure("cyclic source hierarchy")
			seen[ancestor] = true
			var transform: Dictionary = nodes[ancestor]
			if transform.get("matrix", [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]) != [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1] or transform.get("translation", [0, 0, 0]) != [0, 0, 0] or transform.get("rotation", [0, 0, 0, 1]) != [0, 0, 0, 1] or transform.get("scale", [1, 1, 1]) != [1, 1, 1]:
				return _shared_failure("nonidentity static source frame")
			ancestor = int(parents.get(ancestor, -1))
		for animation in document.get("animations", []):
			if not animation is Dictionary or not animation.get("channels") is Array:
				return _shared_failure("malformed source animation")
			for channel in animation.channels:
				if not channel is Dictionary or not channel.get("target") is Dictionary or seen.has(int(channel.target.get("node", -1))):
					return _shared_failure("animated shared source chain")
		var sources: Variant = JSON.parse_string(str(extras.get("source_components", "null")))
		if not sources is Array or sources.is_empty():
			return _shared_failure("missing source component inventory")
		var source_names := {}
		for source_name in sources:
			if not source_name is String or not source_name.begins_with("LOD0_") or source_names.has(source_name) or source_name in ["LOD0_FrontBumper", "LOD0_FrontFender_L", "LOD0_FrontFender_R"]:
				return _shared_failure("invalid shared source component")
			source_names[source_name] = true
		var meshes: Variant = document.get("meshes")
		var accessors: Variant = document.get("accessors")
		var materials: Variant = document.get("materials")
		if not meshes is Array or not accessors is Array or not materials is Array or not _shared_index(node.get("mesh"), meshes.size()):
			return _shared_failure("invalid source mesh index")
		for other_index in nodes.size():
			if other_index == index:
				continue
			var other: Dictionary = nodes[other_index]
			var other_name := str(other.get("name", ""))
			if other.get("mesh", -1) == node.mesh or (other_name.begins_with("LOD2_Batch_") and other_name.ends_with("_Visual_LOD2_Material_Paint_BoundaryRemainder")):
				return _shared_failure("duplicate physical shared source instance retained")
		var mesh: Variant = meshes[int(node.mesh)]
		if not mesh is Dictionary or not mesh.get("primitives") is Array or mesh.primitives.size() != 1 or mesh.has("weights"):
			return _shared_failure("one static paint primitive required")
		var primitive: Variant = mesh.primitives[0]
		if not primitive is Dictionary or primitive.get("mode", 4) != 4 or primitive.has("targets") or not primitive.get("attributes") is Dictionary or not _shared_index(primitive.get("material"), materials.size()) or materials[int(primitive.material)].get("name") != "Material_Paint":
			return _shared_failure("non-paint or non-triangle shared primitive")
		var field_counts := {}
		for field in ["POSITION", "NORMAL", "TEXCOORD_0"]:
			if not _shared_index(primitive.attributes.get(field), accessors.size()):
				return _shared_failure("missing shared vertex field")
			var accessor: Dictionary = accessors[int(primitive.attributes[field])]
			var count: Variant = accessor.get("count")
			if typeof(count) not in [TYPE_INT, TYPE_FLOAT] or not is_finite(float(count)) or count <= 0 or float(count) != int(count):
				return _shared_failure("invalid shared vertex count")
			field_counts[field] = int(count)
		if field_counts.POSITION != field_counts.NORMAL or field_counts.POSITION != field_counts.TEXCOORD_0 or not _shared_index(primitive.get("indices"), accessors.size()):
			return _shared_failure("incomplete indexed shared field domain")
		var index_count: Variant = accessors[int(primitive.indices)].get("count")
		if typeof(index_count) not in [TYPE_INT, TYPE_FLOAT] or not is_finite(float(index_count)) or index_count <= 0 or float(index_count) != int(index_count) or int(index_count) % 3 != 0:
			return _shared_failure("invalid shared triangle count")
		members[name] = {"name": name, "parent": "AssetRoot", "levels": [1, 2],
			"vertices": field_counts.POSITION, "triangles": int(index_count) / 3,
			"source_components": sources, "material": "Material_Paint"}
	if members.size() > 1:
		return _shared_failure("only one shared static assembly is supported")
	if members.is_empty():
		return {"members": members, "errors": []}
	# Bind complete native fields from a separately loaded raw import. Godot may
	# compress/reorder mesh fields, so compare the saved wrapper to this actual
	# pinned-import result without inventing a source-space error allowance.
	var raw_scene := ResourceLoader.load(path, "PackedScene", ResourceLoader.CACHE_MODE_IGNORE_DEEP) as PackedScene
	if raw_scene == null:
		return _shared_failure("could not read the actual raw imported scene")
	var raw := raw_scene.instantiate()
	var pending: Array[Node] = [raw]
	var found := {}
	while not pending.is_empty():
		var node := pending.pop_back() as Node
		for child in node.get_children():
			pending.append(child)
		var name := str(node.name)
		if not members.has(name):
			continue
		if found.has(name) or not node is MeshInstance3D or node.mesh == null or node.mesh.get_surface_count() != 1:
			raw.free()
			return _shared_failure("ambiguous raw native shared mesh")
		found[name] = true
		members[name]["native_fields_sha256"] = _shared_native_fields(node, raw)
		var paint := _shared_paint_response(node.mesh.surface_get_material(0), "bound")
		if paint.has("error"):
			raw.free()
			return _shared_failure(paint.error)
		members[name]["native_paint_response"] = paint
	raw.free()
	if found.size() != members.size():
		return _shared_failure("raw import omitted declared shared geometry")
	return {"members": members, "errors": []}


static func _shared_native_fields(node: MeshInstance3D, asset: Node) -> String:
	var chain: Array = []
	var current: Node = node
	while current != asset and current != null:
		chain.append([str(current.name), current.transform if current is Node3D else null])
		current = current.get_parent()
	var fields := [chain, node.mesh.surface_get_arrays(0), node.mesh.surface_get_format(0),
		node.mesh.surface_get_primitive_type(0), node.mesh.get_blend_shape_count()]
	var hashing := HashingContext.new()
	hashing.start(HashingContext.HASH_SHA256)
	hashing.update(var_to_bytes(fields))
	return hashing.finish().hex_encode()


static func _shared_paint_response(material: Material, texture_state: String) -> Dictionary:
	if not material is StandardMaterial3D or texture_state not in ["bound", "detached"]:
		return {"error": "unsupported native paint or texture state"}
	var values: Array = []
	var textures := {}
	var properties := material.get_property_list()
	properties.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a.name) < str(b.name))
	for property in properties:
		var name: String = str(property.name)
		if (int(property.usage) & PROPERTY_USAGE_STORAGE) == 0 or name.begins_with("metadata/") or name in ["resource_name", "resource_path", "resource_local_to_scene"]:
			continue
		var value: Variant = material.get(name)
		var texture_property: bool = int(property.type) == TYPE_OBJECT and "Texture2D" in str(property.get("hint_string", ""))
		if texture_property:
			if value == null:
				continue
			if texture_state == "detached" or not value is Texture2D or value.resource_path.is_empty() or not FileAccess.file_exists(value.resource_path):
				return {"error": "unexpected or unbound native paint texture"}
			textures[name] = {"class": value.get_class(), "width": value.get_width(), "height": value.get_height(),
				"source_sha256": FileAccess.get_sha256(value.resource_path)}
			continue
		if value is Object:
			return {"error": "unexpected paint script, pass or nontexture resource"}
		values.append([name, value])
	var hashing := HashingContext.new()
	hashing.start(HashingContext.HASH_SHA256)
	hashing.update(var_to_bytes(values))
	return {"scalar_state_sha256": hashing.finish().hex_encode(), "texture_sources": textures,
		"texture_scope": "actual native texture class/dimensions and source bytes; shader sampling requires rendered QA"}


static func shared_static_observe(asset: Node, plan: Dictionary, normalize: bool, texture_state: String = "bound") -> Dictionary:
	if not plan.errors.is_empty():
		return plan
	var remaining: Dictionary = plan.members.duplicate(true)
	var rows: Array = []
	var pending: Array[Node] = [asset]
	var to_normalize: Array[Node] = []
	while not pending.is_empty():
		var node := pending.pop_back() as Node
		for child in node.get_children():
			pending.append(child)
		var extras: Variant = node.get_meta("extras", {})
		if not extras is Dictionary:
			return _shared_failure("invalid imported extras")
		var raw_declared: bool = extras.has("shared_lod_levels")
		var direct_declared: bool = node.has_meta("shared_lod_levels")
		if not raw_declared and not direct_declared and not plan.members.has(str(node.name)):
			continue
		var name := str(node.name)
		if not remaining.has(name) or not raw_declared or not _shared_levels(extras.shared_lod_levels) or typeof(extras.get("lod_index")) not in [TYPE_INT, TYPE_FLOAT] or extras.lod_index != 1:
			return _shared_failure("missing, duplicate or undeclared imported member: " + name)
		if normalize and direct_declared:
			return _shared_failure("reserved normalized metadata already present")
		if not normalize and (not direct_declared or typeof(node.get_meta("shared_lod_levels")) != TYPE_PACKED_INT32_ARRAY or node.get_meta("shared_lod_levels") != PackedInt32Array([1, 2])):
			return _shared_failure("missing or changed typed normalized declaration")
		if not node is MeshInstance3D or node.mesh == null or not node.get_parent() is Node3D or str(node.get_parent().name) != "AssetRoot" or node.get_parent().transform != Transform3D.IDENTITY or node.transform != Transform3D.IDENTITY or node.mesh.get_surface_count() != 1 or node.mesh.get_blend_shape_count() != 0 or node.skin != null or node.get_child_count() != 0:
			return _shared_failure("invalid imported static mesh structure")
		var expected: Dictionary = remaining[name]
		if JSON.parse_string(str(extras.get("source_components", "null"))) != expected.source_components:
			return _shared_failure("imported source component inventory differs")
		var material: Material = node.get_active_material(0)
		if material == null or material != node.mesh.surface_get_material(0) or material.resource_name != "Material_Paint" or node.material_override != null or node.material_overlay != null or node.mesh.surface_get_primitive_type(0) != Mesh.PRIMITIVE_TRIANGLES:
			return _shared_failure("imported shared paint response/primitive differs")
		var arrays: Array = node.mesh.surface_get_arrays(0)
		var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
		var uv: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV]
		var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
		if vertices.size() != expected.vertices or normals.size() != vertices.size() or uv.size() != vertices.size() or indices.size() != int(expected.triangles) * 3:
			return _shared_failure("imported shared field counts differ")
		if _shared_native_fields(node, asset) != expected.native_fields_sha256:
			return _shared_failure("imported shared fields or ancestor frames differ from raw import")
		var paint := _shared_paint_response(material, texture_state)
		if paint.has("error"):
			return _shared_failure(paint.error)
		if paint.scalar_state_sha256 != expected.native_paint_response.scalar_state_sha256 or (texture_state == "bound" and paint.texture_sources != expected.native_paint_response.texture_sources):
			return _shared_failure("imported shared paint response differs from raw import")
		rows.append(expected.duplicate(true))
		to_normalize.append(node)
		remaining.erase(name)
	if not remaining.is_empty():
		return _shared_failure("declared source member absent from import")
	if normalize:
		for node in to_normalize:
			node.set_meta("shared_lod_levels", PackedInt32Array([1, 2]))
	return {"errors": [], "members": rows, "physical_instances": rows.size(),
		"texture_state": texture_state,
		"declaration": "exact static [1,2]; actual stored instance counted once"}


func _strip_texture_uids(text: String) -> String:
	var pattern := RegEx.new()
	if pattern.compile("(?m)^(\\[ext_resource type=\"Texture2D\") uid=\"uid://[^\"]*\"") != OK:
		push_error("Could not compile portable texture UID normalizer")
		_failed = true
		return text
	return pattern.sub(text, "$1", true)


# The importer extracts the GLB's embedded textures next to the scene it
# imported from. Those files are Blender-composed bytes of sourced CC0 maps
# (roughness and metalness packed, colour with opacity), so they live with the
# other sourced material under assets/vehicles/sourced/, which the release
# presets exclude until the rights records are approved (Q-023, Q-037). The
# stage's import UIDs are dropped so the repository resolves them by path.
const EXTRACTED_PREFIX := "res://assets/vehicles/hero-gt/hero-gt_"
const SOURCED_PREFIX := "res://assets/vehicles/sourced/hero-gt/hero-gt_"


func _redirect_extracted_textures(text: String) -> String:
	var uid_pattern := RegEx.new()
	if uid_pattern.compile("\\[ext_resource type=\"Texture2D\" uid=\"uid://[^\"]*\" path=\"" + EXTRACTED_PREFIX.replace("/", "\\/")) != OK:
		push_error("Could not compile texture redirect")
		return text
	text = uid_pattern.sub(text, "[ext_resource type=\"Texture2D\" path=\"" + SOURCED_PREFIX, true)
	return text.replace(EXTRACTED_PREFIX, SOURCED_PREFIX)


# A scene that names a missing ext_resource fails to load outright, so the
# release build, which excludes the sourced folder, would lose the whole
# vehicle. The texture references leave the scene and go to a sidecar next to
# it; VehicleVisualRig binds each one that exists at runtime, and the
# packaged game draws the untextured materials until the rights records clear.
func _detach_textures(text: String, sidecar_path: String, vehicle: String) -> String:
	var ext_pattern := RegEx.new()
	if ext_pattern.compile("^\\[ext_resource type=\"Texture2D\" path=\"([^\"]+)\" id=\"([^\"]+)\"\\]$") != OK:
		push_error("Could not compile texture ext_resource pattern")
		_failed = true
		return text
	var slot_pattern := RegEx.new()
	if slot_pattern.compile("^(\\w+_texture) = ExtResource\\(\"([^\"]+)\"\\)$") != OK:
		push_error("Could not compile texture slot pattern")
		_failed = true
		return text
	var name_pattern := RegEx.new()
	if name_pattern.compile("^resource_name = \"([^\"]+)\"$") != OK:
		push_error("Could not compile resource name pattern")
		_failed = true
		return text
	var paths := {}
	var kept: PackedStringArray = []
	var bindings := {}
	var material := ""
	for line in text.split("\n"):
		var ext := ext_pattern.search(line)
		if ext != null:
			if vehicle == "endurance-sedan" and (not ext.get_string(1).begins_with("res://assets/vehicles/endurance-sedan/") or ext.get_string(1).contains("\\") or ".." in ext.get_string(1).split("/") or not FileAccess.file_exists(ext.get_string(1))):
				push_error("Sedan texture is missing or outside its portable asset directory: " + ext.get_string(1))
				_failed = true
				return text
			paths[ext.get_string(2)] = ext.get_string(1)
			continue
		if line.begins_with("[sub_resource type=\"StandardMaterial3D\""):
			material = ""
		elif line.begins_with("["):
			material = ""
		var named := name_pattern.search(line)
		if named != null:
			material = named.get_string(1)
		var slot := slot_pattern.search(line)
		if slot != null and paths.has(slot.get_string(2)):
			if material.is_empty():
				push_error("Texture slot outside a named material: %s" % line)
				_failed = true
				return text
			if not bindings.has(material):
				bindings[material] = {}
			if bindings[material].has(slot.get_string(1)) and bindings[material][slot.get_string(1)] != paths[slot.get_string(2)]:
				push_error("Named material has conflicting texture bindings: " + material)
				_failed = true
				return text
			bindings[material][slot.get_string(1)] = paths[slot.get_string(2)]
			continue
		kept.append(line)
	var names := bindings.keys()
	names.sort()
	var ordered := {}
	for key in names:
		var slots: Dictionary = bindings[key]
		var slot_names := slots.keys()
		slot_names.sort()
		var ordered_slots := {}
		for slot_name in slot_names:
			ordered_slots[slot_name] = slots[slot_name]
		ordered[key] = ordered_slots
	var sidecar := FileAccess.open(sidecar_path, FileAccess.WRITE)
	if sidecar == null:
		push_error("Could not write texture sidecar %s" % sidecar_path)
		_failed = true
		return text
	sidecar.store_string(JSON.stringify({"schema": 1, "materials": ordered}, "  ") + "\n")
	sidecar.close()
	print("CANNONBALL_PACKED_TEXTURES_DETACHED materials=%d textures=%d sidecar=%s" % [ordered.size(), paths.size(), sidecar_path])
	return "\n".join(kept)


func _assign_owner(node: Node, scene_owner: Node) -> void:
	for child in node.get_children():
		child.owner = scene_owner
		_assign_owner(child, scene_owner)


func _specular_error(message: String) -> Dictionary:
	_failed = true
	push_error("SCREEN_SPECULAR: " + message)
	return {}


func _screen_specular_plan(path: String) -> Dictionary:
	# Read only the original JSON; a second GLTFDocument would duplicate imported images.
	var bytes := FileAccess.get_file_as_bytes(path)
	if bytes.size() < 20 or bytes.decode_u32(0) != 0x46546c67 or bytes.decode_u32(4) != 2 or bytes.decode_u32(8) != bytes.size():
		return _specular_error("Invalid input GLB header")
	var cursor := 12
	var json_text := ""
	while cursor < bytes.size():
		if cursor + 8 > bytes.size():
			return _specular_error("Truncated GLB chunk header")
		var size := int(bytes.decode_u32(cursor))
		var kind := bytes.decode_u32(cursor + 4)
		if size % 4 != 0 or cursor + 8 + size > bytes.size():
			return _specular_error("Invalid GLB chunk bounds")
		if cursor == 12 and kind != 0x4e4f534a:
			return _specular_error("GLB JSON must be the first chunk")
		if kind == 0x4e4f534a:
			if not json_text.is_empty():
				return _specular_error("Duplicate GLB JSON chunk")
			json_text = bytes.slice(cursor + 8, cursor + 8 + size).get_string_from_utf8()
		cursor += 8 + size
	var parser := JSON.new()
	if parser.parse(json_text) != OK or not parser.data is Dictionary:
		return _specular_error("GLB JSON must be an object")
	return _screen_specular_document(parser.data)


func _screen_specular_document(document: Dictionary) -> Dictionary:
	var materials: Variant = document.get("materials", [])
	var required: Variant = document.get("extensionsRequired", [])
	var used: Variant = document.get("extensionsUsed", [])
	if not materials is Array or not required is Array or not used is Array or SPECULAR_EXTENSION in required:
		return _specular_error("Invalid material/extension inventory or required specular extension")
	var source_index := -1
	var factor := 1.0
	var screen_names := 0
	for index in materials.size():
		var material: Variant = materials[index]
		if not material is Dictionary or not material.get("extensions", {}) is Dictionary or not material.get("extras", {}) is Dictionary:
			return _specular_error("Malformed source material")
		var extensions: Dictionary = material.get("extensions", {})
		var extras: Dictionary = material.get("extras", {})
		if material.get("name", "") == "Material_Screen":
			screen_names += 1
		if extras.has(SPECULAR_META) or material.has(SPECULAR_META):
			return _specular_error("Reserved source specular metadata")
		if not extensions.has(SPECULAR_EXTENSION):
			continue
		var scalar: Variant = extensions[SPECULAR_EXTENSION]
		var pbr: Variant = material.get("pbrMetallicRoughness", {})
		if source_index != -1 or not scalar is Dictionary or scalar.size() > 1 or (scalar.size() == 1 and not scalar.has("specularFactor")):
			return _specular_error("Only one scalar-only Screen declaration is supported")
		var value: Variant = scalar.get("specularFactor", 1.0)
		if typeof(value) not in [TYPE_INT, TYPE_FLOAT] or not is_finite(float(value)) or float(value) < 0.0 or float(value) > 1.0:
			return _specular_error("Specular factor must be a finite number in [0, 1]")
		if material.get("name", "") != "Material_Screen" or extras.get("cv_shader", "") != "standard" or not pbr is Dictionary or typeof(pbr.get("metallicFactor")) not in [TYPE_INT, TYPE_FLOAT] or float(pbr.metallicFactor) != 0.0 or pbr.has("metallicRoughnessTexture"):
			return _specular_error("Specular declaration is outside the standard dielectric Screen domain")
		for unsupported in ["KHR_materials_ior", "KHR_materials_transmission", "KHR_materials_volume", "KHR_materials_pbrSpecularGlossiness", "KHR_materials_unlit"]:
			if extensions.has(unsupported):
				return _specular_error("Unsupported Screen extension combination: " + unsupported)
		source_index = index
		factor = float(value)
	if source_index == -1:
		return {"occurrences": {}}
	if screen_names != 1 or SPECULAR_EXTENSION not in used:
		return _specular_error("Ambiguous Screen name or missing used-extension declaration")
	var nodes: Variant = document.get("nodes")
	var meshes: Variant = document.get("meshes")
	var accessors: Variant = document.get("accessors")
	if not nodes is Array or not meshes is Array or not accessors is Array:
		return _specular_error("Missing source primitive inventory")
	var parents := {}
	for index in nodes.size():
		if not nodes[index] is Dictionary or not nodes[index].get("children", []) is Array:
			return _specular_error("Malformed source node")
		for child in nodes[index].get("children", []):
			if typeof(child) not in [TYPE_INT, TYPE_FLOAT] or float(child) != int(child) or int(child) < 0 or int(child) >= nodes.size() or parents.has(int(child)):
				return _specular_error("Invalid or ambiguous source parent")
			parents[int(child)] = index
	var occurrences := {}
	for index in nodes.size():
		var node: Dictionary = nodes[index]
		if not node.has("mesh"):
			continue
		var mesh_index: Variant = node.mesh
		if typeof(mesh_index) not in [TYPE_INT, TYPE_FLOAT] or float(mesh_index) != int(mesh_index) or int(mesh_index) < 0 or int(mesh_index) >= meshes.size() or not meshes[int(mesh_index)] is Dictionary or not meshes[int(mesh_index)].get("primitives") is Array:
			return _specular_error("Malformed source mesh inventory")
		var primitives: Array = meshes[int(mesh_index)].primitives
		for surface in primitives.size():
			var primitive: Variant = primitives[surface]
			if not primitive is Dictionary:
				return _specular_error("Malformed source primitive")
			if primitive.get("material", -1) != source_index:
				continue
			var names: PackedStringArray = []
			var seen := {}
			var ancestor: int = index
			while ancestor >= 0:
				var name: Variant = nodes[ancestor].get("name")
				if seen.has(ancestor) or not name is String or name.is_empty() or "/" in name or ":" in name or name in [".", ".."]:
					return _specular_error("Invalid source Screen ancestry")
				seen[ancestor] = true
				names.insert(0, name)
				ancestor = int(parents.get(ancestor, -1))
			var attributes: Variant = primitive.get("attributes", {})
			if not attributes is Dictionary:
				return _specular_error("Malformed primitive attributes")
			var accessor: Variant = primitive.get("indices", attributes.get("POSITION", -1))
			if typeof(accessor) not in [TYPE_INT, TYPE_FLOAT] or float(accessor) != int(accessor) or int(accessor) < 0 or int(accessor) >= accessors.size() or not accessors[int(accessor)] is Dictionary:
				return _specular_error("Missing Screen triangle accessor")
			var count: Variant = accessors[int(accessor)].get("count", -1)
			if typeof(count) not in [TYPE_INT, TYPE_FLOAT] or float(count) != int(count) or int(count) <= 0 or int(count) % 3 != 0 or primitive.get("mode", 4) != 4:
				return _specular_error("Screen primitive must contain triangles")
			var path := "/".join(names)
			var key := path + "#" + str(surface)
			if occurrences.has(key):
				return _specular_error("Ambiguous source Screen primitive path")
			occurrences[key] = {"path": path, "surface": surface, "surface_count": primitives.size(), "triangles": int(count) / 3}
	if occurrences.is_empty():
		return _specular_error("Declared Screen has no source primitive")
	return {"occurrences": occurrences, "factor": factor}


func _bind_screen_specular(instance: Node, plan: Dictionary) -> void:
	var remaining: Dictionary = plan.occurrences.duplicate(true)
	var targets := {}
	var stack: Array[Node] = [instance]
	while not stack.is_empty():
		var node := stack.pop_back() as Node
		for child in node.get_children():
			stack.append(child)
		if not node is MeshInstance3D or node.mesh == null:
			continue
		for surface in node.mesh.get_surface_count():
			var material: Material = node.mesh.surface_get_material(surface)
			if material == null:
				continue
			var extras: Variant = material.get_meta("extras", {})
			if material.has_meta(SPECULAR_META) or (extras is Dictionary and extras.has(SPECULAR_META)):
				_specular_error("Imported material already has reserved specular metadata")
				return
			if plan.occurrences.is_empty() or material.resource_name != "Material_Screen":
				continue
			var path := str(instance.get_path_to(node))
			var key := path + "#" + str(surface)
			if not remaining.has(key):
				key = str(instance.name) + "/" + key
			if not remaining.has(key):
				_specular_error("Unexpected imported Screen primitive: " + path)
				return
			var expected: Dictionary = remaining[key]
			var arrays: Array = node.mesh.surface_get_arrays(surface)
			var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var count := vertices.size() if indices.is_empty() else indices.size()
			if not material is StandardMaterial3D or not extras is Dictionary or extras.get("cv_shader", "") != "standard" or material.metallic != 0.0 or material.shading_mode != BaseMaterial3D.SHADING_MODE_PER_PIXEL or material.specular_mode != BaseMaterial3D.SPECULAR_SCHLICK_GGX or node.mesh.get_surface_count() != expected.surface_count or count != expected.triangles * 3 or node.mesh.surface_get_primitive_type(surface) != Mesh.PRIMITIVE_TRIANGLES:
				_specular_error("Imported Screen material or primitive differs from source: " + path)
				return
			targets[material.get_instance_id()] = material
			remaining.erase(key)
	if not remaining.is_empty():
		_specular_error("Missing imported Screen primitives: " + str(remaining.keys()))
		return
	# All source/current pairs are validated before any metadata assignment or output write.
	for material in targets.values():
		material.set_meta(SPECULAR_META, {"schema": "khr-specular-f0.v1", "specular_factor": plan.factor})
	plan["bound_materials"] = targets.size()


func _preserve_screen_specular_precision(text: String, plan: Dictionary) -> String:
	# ResourceSaver uses shortened float text for metadata. Preserve the original
	# native-decoded binary64 scalar through its text round-trip; other fields stay exact.
	var lines := text.split("\n")
	var inside := false
	var rewritten := 0
	var standard_resource := false
	var screen_resource := false
	for index in lines.size():
		if lines[index].begins_with("["):
			standard_resource = lines[index].begins_with('[sub_resource type="StandardMaterial3D" ')
			screen_resource = false
		elif standard_resource and lines[index].begins_with("resource_name = "):
			screen_resource = lines[index] == 'resource_name = "Material_Screen"'
		elif lines[index] == "metadata/" + SPECULAR_META + " = {":
			if not standard_resource or not screen_resource:
				_specular_error("Reserved metadata is outside its identified Screen material resource")
				return text
			inside = true
		elif inside and lines[index].begins_with('"specular_factor": '):
			lines[index] = '"specular_factor": ' + JSON.stringify(plan.factor, "", true, true)
			rewritten += 1
		elif inside and lines[index] == "}":
			inside = false
	if inside or rewritten != plan.bound_materials:
		_specular_error("Packed specular metadata did not preserve its complete scalar inventory")
	return "\n".join(lines)
