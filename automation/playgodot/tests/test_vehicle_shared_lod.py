from __future__ import annotations

import copy
import hashlib
import json
import os
import re
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]
RIG = ROOT / "game/Vehicle/VehicleVisualRig.cs"
LEVELS = [0, 1, 1, 2, 2, 1, 0]
NEGATIVES = [
    "array", "float-array", "empty", "missing-level", "reversed", "duplicate-level",
    "extra-level", "zero-level", "large-level", "boolean", "string", "missing-normalized",
    "wrong-asset", "not-distributed", "wrong-name", "lod-parent", "moving-parent",
    "nonmesh", "missing-mesh", "empty-mesh", "primitive-mesh", "multiple-surfaces", "skin",
    "wrong-material", "duplicate-member",
]


def _validate_sequence(packet: dict) -> None:
    members = packet["members"]
    assert members and len(packet["states"]) == len(LEVELS)
    assert all(row["levels"] in ([0], [1], [2], [1, 2], [], [0, 1, 2]) for row in members.values())
    for level, state in zip(LEVELS, packet["states"], strict=True):
        assert state["lod"] == level and set(state["nodes"]) == set(members)
        drawn, rids = 0, set()
        for path, member in members.items():
            actual = state["nodes"][path]
            visible = level in member["levels"]
            assert actual["visible"] == visible and actual["visible_in_tree"] == visible
            for field in ("node_id", "mesh_rid", "fields_sha256", "triangles"):
                assert actual[field] == member[field], (path, level, field)
            if visible:
                drawn += member["triangles"]
                rids.add(member["mesh_rid"])
        assert state["drawn_triangles"] == drawn
        assert state["unique_drawn_meshes"] == len(rids)
    assert packet["stored_triangles_before"] == packet["stored_triangles_after"]
    assert packet["stored_triangles_before"] == sum(m["triangles"] for m in members.values())


def _host_packet() -> dict:
    members = {
        "exclusive0": {"levels": [0], "node_id": "10", "mesh_rid": "100",
                       "fields_sha256": "a" * 64, "triangles": 12},
        "shared": {"levels": [1, 2], "node_id": "11", "mesh_rid": "101",
                   "fields_sha256": "b" * 64, "triangles": 12},
    }
    states = []
    for level in LEVELS:
        nodes = {}
        for name, member in members.items():
            nodes[name] = {k: v for k, v in member.items() if k != "levels"}
            nodes[name].update(visible=level in member["levels"],
                               visible_in_tree=level in member["levels"])
        states.append({"lod": level, "nodes": nodes, "drawn_triangles": 12,
                       "unique_drawn_meshes": 1})
    return {"members": members, "states": states,
            "stored_triangles_before": 24, "stored_triangles_after": 24}


def test_shared_lod_observation_reader_rejects_missing_or_changed_native_state() -> None:
    packet = _host_packet()
    _validate_sequence(packet)
    changes = {
        "old-runtime-hides-shared-at2": lambda p: p["states"][3]["nodes"]["shared"].update(
            visible=False, visible_in_tree=False),
        "ancestor-hidden": lambda p: p["states"][1]["nodes"]["shared"].update(
            visible_in_tree=False),
        "missing-member": lambda p: p["states"][1]["nodes"].pop("shared"),
        "extra-physical-copy": lambda p: p["states"][1]["nodes"].update(
            duplicate=copy.deepcopy(p["states"][1]["nodes"]["shared"])),
        "changed-fields": lambda p: p["states"][3]["nodes"]["shared"].update(
            fields_sha256="c" * 64),
        "changed-rid": lambda p: p["states"][3]["nodes"]["shared"].update(mesh_rid="999"),
        "changed-instance": lambda p: p["states"][3]["nodes"]["shared"].update(node_id="999"),
        "changed-count": lambda p: p["states"][3].update(drawn_triangles=0),
        "wrong-active-level": lambda p: p["states"][3].update(lod=1),
        "stored-count-subtraction": lambda p: p.update(stored_triangles_after=12),
    }
    for label, change in changes.items():
        corrupt = copy.deepcopy(packet)
        change(corrupt)
        with pytest.raises(AssertionError):
            _validate_sequence(corrupt)
        assert corrupt != packet, label


PROBE = r'''extends SceneTree
const OUTPUT = @OUTPUT@
const REQUIRED = @REQUIRED@
const NEGATIVES = @NEGATIVES@
const LEVELS = [0, 1, 1, 2, 2, 1, 0]
var report := {"schema": "shared-static-lod-native40.v1", "sequences": [],
    "negatives": [], "isolation": [], "lifecycle": [], "errors": []}

func _initialize() -> void:
    run_fixture.call_deferred()

func _check(value: bool, message: String) -> void:
    if not value: report.errors.append(message)

func _mesh() -> ArrayMesh:
    var box := BoxMesh.new()
    var mesh := ArrayMesh.new()
    mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, box.surface_get_arrays(0))
    var material := StandardMaterial3D.new()
    material.resource_name = "Material_Paint"
    mesh.surface_set_material(0, material)
    return mesh

func _part(parent: Node, name: String) -> MeshInstance3D:
    var part := MeshInstance3D.new()
    part.name = name
    part.mesh = _mesh()
    parent.add_child(part)
    return part

func _fixture(mode: String) -> Node3D:
    var rig := Node3D.new()
    rig.set_script(load("res://game/Vehicle/VehicleVisualRig.cs"))
    var setup: Resource = ResourceLoader.load("res://game/Vehicle/Setups/EnduranceSedan.tres",
        "", ResourceLoader.CACHE_MODE_IGNORE)
    if mode in ["hero", "wrong-asset"]: setup.set("AssetId", "hero-gt")
    if mode in ["hero", "not-distributed"]: setup.set("DistributedLodGeometry", false)
    rig.set("RigSetup", setup)
    # Standalone wrapper: no vehicle/presenter or input/physics callbacks.
    rig.set("PresentationSetup", load("res://game/Vehicle/Setups/EnduranceSedanPresentation.tres"))
    rig.process_mode = Node.PROCESS_MODE_DISABLED
    var nodes: Dictionary = {}
    for name in REQUIRED:
        var node := Node3D.new()
        node.name = name
        (rig if name == "AssetRoot" else nodes.AssetRoot).add_child(node)
        nodes[name] = node
    for level in range(3): _part(nodes["Visual_LOD%d" % level], "LOD%d_Exclusive" % level)
    var shared := _part(nodes.Visual_LOD1 if mode == "hero" else nodes.AssetRoot,
        "LOD1_SharedStaticPaint")
    if mode not in ["absent", "hero"]:
        shared.set_meta("shared_lod_levels", PackedInt32Array([1, 2]))
        shared.set_meta("extras", {"shared_lod_levels": [1, 2]})
    match mode:
        "array": shared.set_meta("shared_lod_levels", [1, 2])
        "float-array": shared.set_meta("shared_lod_levels", PackedFloat32Array([1, 2]))
        "empty": shared.set_meta("shared_lod_levels", PackedInt32Array())
        "missing-level": shared.set_meta("shared_lod_levels", PackedInt32Array([1]))
        "reversed": shared.set_meta("shared_lod_levels", PackedInt32Array([2, 1]))
        "duplicate-level": shared.set_meta("shared_lod_levels", PackedInt32Array([1, 1]))
        "extra-level": shared.set_meta("shared_lod_levels", PackedInt32Array([1, 2, 2]))
        "zero-level": shared.set_meta("shared_lod_levels", PackedInt32Array([0, 2]))
        "large-level": shared.set_meta("shared_lod_levels", PackedInt32Array([1, 3]))
        "boolean": shared.set_meta("shared_lod_levels", true)
        "string": shared.set_meta("shared_lod_levels", "1,2")
        "missing-normalized": shared.remove_meta("shared_lod_levels")
        "wrong-name": shared.name = "LOD0_SharedStaticPaint"
        "lod-parent": shared.reparent(nodes.Visual_LOD1, false)
        "moving-parent": shared.reparent(nodes.Wheel_FR, false)
        "nonmesh": nodes.Camera_ChaseTarget.set_meta("shared_lod_levels", PackedInt32Array([1, 2]))
        "missing-mesh": shared.mesh = null
        "empty-mesh": shared.mesh = ArrayMesh.new()
        "primitive-mesh": shared.mesh = BoxMesh.new()
        "multiple-surfaces":
            shared.mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES,
                shared.mesh.surface_get_arrays(0))
        "skin": shared.skin = Skin.new()
        "wrong-material": shared.mesh.surface_get_material(0).resource_name = "Material_Glass"
        "duplicate-member":
            var extra := shared.duplicate()
            extra.name = "LOD1_SecondSharedPaint"
            nodes.AssetRoot.add_child(extra)
    return rig

func _hash(part: MeshInstance3D) -> String:
    var hash := HashingContext.new()
    hash.start(HashingContext.HASH_SHA256)
    hash.update(var_to_bytes([part.transform, part.layers, part.cast_shadow]))
    if part.mesh != null:
        for surface in range(part.mesh.get_surface_count()):
            var primitive: Variant = null
            if part.mesh is ArrayMesh: primitive = part.mesh.surface_get_primitive_type(surface)
            hash.update(var_to_bytes([part.mesh.get_class(), primitive,
                part.mesh.surface_get_arrays(surface)]))
            for material in [part.mesh.surface_get_material(surface),
                    part.get_active_material(surface)]:
                if material == null: continue
                hash.update(var_to_bytes(str(material.get_rid().get_id())))
                for field in material.get_property_list():
                    if int(field.usage) & PROPERTY_USAGE_STORAGE:
                        var value: Variant = material.get(field.name)
                        if value is Resource:
                            value = [value.get_class(), str(value.get_instance_id()),
                                value.resource_path]
                        hash.update(var_to_bytes([str(field.name), value]))
    return hash.finish().hex_encode()

func _triangles(part: MeshInstance3D) -> int:
    var total := 0
    if part.mesh != null:
        for surface in range(part.mesh.get_surface_count()):
            var arrays := part.mesh.surface_get_arrays(surface)
            var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
            var count: int = (indices.size() if not indices.is_empty()
                else arrays[Mesh.ARRAY_VERTEX].size())
            total += count / 3
    return total

func _rows(rig: Node) -> Dictionary:
    var rows: Dictionary = {}
    for node in rig.find_children("*", "MeshInstance3D", true, false):
        if node.get_meta("vehicle_runtime_generated", false):
            _check(not node.is_visible_in_tree(), "Unexpected visible generated geometry")
            continue
        var part := node as MeshInstance3D
        rows[str(rig.get_path_to(part))] = {"node_id": str(part.get_instance_id()),
            "mesh_rid": str(part.mesh.get_rid().get_id()) if part.mesh != null else "missing",
            "fields_sha256": _hash(part), "triangles": _triangles(part),
            "visible": part.visible, "visible_in_tree": part.is_visible_in_tree()}
    return rows

func _stored(rows: Dictionary) -> int:
    var total := 0
    for part in rows.values(): total += part.triangles
    return total

func _level_domain(rig: Node, part: MeshInstance3D) -> Array:
    if part.has_meta("shared_lod_levels"): return [1, 2]
    if rig.get("RigSetup").get("DistributedLodGeometry"):
        for level in range(3):
            if str(part.name).begins_with("LOD%d_" % level): return [level]
    else:
        var ancestor: Node = part
        while ancestor != rig and ancestor != null:
            for level in range(3):
                if str(ancestor.name) == "Visual_LOD%d" % level: return [level]
            if (str(ancestor.name).begins_with("Wheel_")
                    or str(ancestor.name).begins_with("Suspension_")):
                return [0]
            ancestor = ancestor.get_parent()
    return [0, 1, 2] if part.is_visible_in_tree() else []

func _sequence(rig: Node, label: String) -> Dictionary:
    var members := _rows(rig)
    for path in members:
        members[path].erase("visible")
        members[path].erase("visible_in_tree")
        members[path]["levels"] = _level_domain(rig, rig.get_node(path))
    var packet := {"label": label, "members": members, "states": [],
        "stored_triangles_before": _stored(members)}
    for level in LEVELS:
        rig.call("SetLod", level)
        var rows := _rows(rig)
        var drawn := 0
        var resources: Dictionary = {}
        for part in rows.values():
            if part.visible_in_tree:
                drawn += part.triangles
                resources[part.mesh_rid] = true
        packet.states.append({"lod": rig.get("ActiveLod"), "nodes": rows,
            "drawn_triangles": drawn, "unique_drawn_meshes": resources.size()})
    packet["stored_triangles_after"] = _stored(_rows(rig))
    report.sequences.append(packet)
    return packet

func _free(rig: Node) -> void:
    var ids: Array = [str(rig.get_instance_id())]
    for node in rig.find_children("*", "", true, false): ids.append(str(node.get_instance_id()))
    rig.queue_free()
    await process_frame
    await process_frame
    var retained: Array = []
    for id in ids:
        if is_instance_id_valid(int(id)): retained.append(id)
    report.lifecycle.append({"node_ids": ids, "retained": retained})

func run_fixture() -> void:
    report.engine = Engine.get_version_info()
    for mode in ["shared", "absent", "hero"]:
        print("SHARED_LOD_POSITIVE_BEGIN " + mode)
        var rig := _fixture(mode)
        root.add_child(rig)
        _check(rig.get_meta("automation_state", {}).has("polished_material_surfaces"),
            mode + " ready")
        _sequence(rig, "fixture-" + mode)
        await _free(rig)
        print("SHARED_LOD_POSITIVE_END " + mode)
    for mode in NEGATIVES:
        var rig := _fixture(mode)
        var before := _rows(rig)
        # Off-tree IsVisibleInTree differs; compare local visible and complete fields.
        for part in before.values(): part.erase("visible_in_tree")
        print("SHARED_LOD_NEGATIVE_BEGIN " + mode)
        root.add_child(rig)
        print("SHARED_LOD_NEGATIVE_END " + mode)
        var after := _rows(rig)
        for part in after.values(): part.erase("visible_in_tree")
        var complete: bool = rig.get_meta("automation_state", {}).has("polished_material_surfaces")
        report.negatives.append({"case": mode, "ready_completed": complete,
            "before": before, "after": after})
        await _free(rig)
    var first := _fixture("shared")
    root.add_child(first)
    first.call("SetLod", 1)
    var held := _rows(first)
    for iteration in range(2):
        var second := _fixture("shared")
        root.add_child(second)
        _sequence(second, "simultaneous-%d" % iteration)
        second.call("SetLod", 2)
        report.isolation.append({"first": _rows(first), "held": held,
            "first_id": str(first.get_instance_id()), "second_id": str(second.get_instance_id())})
        await _free(second)
        _check(_rows(first) == held, "Freeing other instance changed first")
    await _free(first)
    for vehicle in ["EnduranceSedan", "HeroGt"]:
        var rig: Node = load("res://game/Vehicle/Visuals/" + vehicle + ".tscn").instantiate()
        rig.process_mode = Node.PROCESS_MODE_DISABLED
        # Isolate source resources from the deliberately standalone wrapper's legacy lamp pass.
        for node in rig.find_children("*", "MeshInstance3D", true, false):
            if node.mesh != null: node.mesh = node.mesh.duplicate(true)
        root.add_child(rig)
        _check(rig.get_meta("automation_state", {}).has("polished_material_surfaces"),
            vehicle + " ready")
        _sequence(rig, "actual-import-" + vehicle)
        await _free(rig)
    var body: Node = load("res://game/Vehicle/CannonballVehicle.cs").new()
    body.set("RigSetup", load("res://game/Vehicle/Setups/HeroGt.tres"))
    body.set("ForceGrayboxVisual", true)
    body.set("freeze", true)
    body.process_mode = Node.PROCESS_MODE_DISABLED
    root.add_child(body)
    report.graybox_has_no_visual_rig = body.get("VisualRig") == null
    await _free(body)
    report.status = "completed" if report.errors.is_empty() else "failed"
    var file := FileAccess.open(OUTPUT, FileAccess.WRITE)
    file.store_string(JSON.stringify(report, "  ", true, true) + "\n")
    file.close()
    # Use the real managed drain/quit owner, including for expected Ready rejections.
    var owner := Node3D.new()
    root.add_child(owner)
    owner.set_script(load("res://game/Main.cs"))
    owner.process_mode = Node.PROCESS_MODE_DISABLED
    owner.notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)
'''


def _inputs(script: Path) -> list[dict]:
    paths = {RIG, Path(__file__), script, ROOT / "project.godot", Path(os.environ["GODOT_BIN"])}
    for relative in ("game", "assets/vehicles", ".godot/mono/temp/bin/Debug"):
        paths.update(p for p in (ROOT / relative).rglob("*") if p.is_file())
    return [{"path": str(p), "bytes": p.stat().st_size,
             "sha256": hashlib.sha256(p.read_bytes()).hexdigest()} for p in sorted(paths)]


@pytest.mark.skipif("GODOT_BIN" not in os.environ, reason="Requires current built official Godot")
def test_shared_static_lod_native_domains_visibility_isolation_and_lifecycle(
    tmp_path: Path,
) -> None:
    """One process batches actual managed controls; never builds or changes the installed asset."""
    out = Path(os.environ.get("PLAYGODOT_ARTIFACT_DIR", str(tmp_path))) / "vehicle-shared-lod"
    out.mkdir(parents=True, exist_ok=False)
    semantic_block = RIG.read_text().split("RequiredSemanticNodes =", 1)[1].split("]", 1)[0]
    names = re.findall(r'"([A-Za-z0-9_]+)"', semantic_block)
    assert len(names) >= 30 and names[0] == "AssetRoot"
    script = out / "probe.gd"
    script.write_text(PROBE.replace("@OUTPUT@", json.dumps((out / "native.json").as_posix()))
                      .replace("@REQUIRED@", json.dumps(names))
                      .replace("@NEGATIVES@", json.dumps(NEGATIVES)), newline="\n")
    before = _inputs(script)
    (out / "inputs-before.json").write_text(json.dumps(before, indent=2) + "\n")
    command = [os.environ["GODOT_BIN"], "--headless", "--single-threaded-scene",
               "--path", str(ROOT), "--script", str(script)]
    env = os.environ.copy()
    env.update({"APPDATA": str(out / "user/roaming"), "LOCALAPPDATA": str(out / "user/local"),
                "XDG_DATA_HOME": str(out / "user/data"),
                "XDG_CONFIG_HOME": str(out / "user/config")})
    try:
        try:
            run = subprocess.run(command, env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, timeout=120)
        except subprocess.TimeoutExpired as error:
            (out / "native.log").write_bytes(error.stdout or b"")
            (out / "command.json").write_text(json.dumps({
                "argv": command, "returncode": None, "timeout_seconds": 120,
                "normal_shutdown": False}, indent=2) + "\n")
            raise
        log = run.stdout.decode(errors="replace")
        (out / "native.log").write_text(log)
        (out / "command.json").write_text(json.dumps({"argv": command, "returncode": run.returncode,
                                                      "environment_overrides": {
                                                          k: env[k] for k in (
                                                              "APPDATA", "LOCALAPPDATA",
                                                              "XDG_DATA_HOME", "XDG_CONFIG_HOME")}},
                                                     indent=2) + "\n")
        assert run.returncode == 0 and "CANNONBALL_SHUTDOWN_OK" in log, log
        assert "v4.7.1.stable.mono.official.a13da4feb" in log, log
        for bad in ("ObjectDB instances leaked", "resources still in use", "RID allocations",
                    "FATAL", "Parse Error", "SCRIPT ERROR:"):
            assert bad not in log, log
        errors = [line for line in log.splitlines() if line.startswith("ERROR:")]
        assert len(errors) == len(NEGATIVES), log
        assert all("InvalidOperationException" in line and "Shared static LOD" in line
                   for line in errors), log
        result = json.loads((out / "native.json").read_text())
        assert result["status"] == "completed" and result["errors"] == [], result
        assert [r["case"] for r in result["negatives"]] == NEGATIVES
        for negative in result["negatives"]:
            assert not negative["ready_completed"] and negative["before"] == negative["after"]
            section = log.split("SHARED_LOD_NEGATIVE_BEGIN " + negative["case"], 1)[1].split(
                "SHARED_LOD_NEGATIVE_END " + negative["case"], 1)[0]
            assert "Shared static LOD" in section, negative["case"]
        assert len(result["sequences"]) == 7
        for sequence in result["sequences"]:
            _validate_sequence(sequence)
        fixture = result["sequences"][0]
        assert sum(m["levels"] == [1, 2] for m in fixture["members"].values()) == 1
        actual = next(r for r in result["sequences"]
                      if r["label"] == "actual-import-EnduranceSedan")
        if os.environ.get("PLAYGODOT_REQUIRE_SHARED_LOD") == "1":
            assert sum(m["levels"] == [1, 2] for m in actual["members"].values()) == 1
        assert len(result["isolation"]) == 2
        assert all(r["first"] == r["held"] and r["first_id"] != r["second_id"]
                   for r in result["isolation"])
        assert len(result["lifecycle"]) == 9 + len(NEGATIVES)
        assert all(not r["retained"] for r in result["lifecycle"])
        assert result["graybox_has_no_visual_rig"]
    finally:
        after = _inputs(script)
        (out / "inputs-after.json").write_text(json.dumps(after, indent=2) + "\n")
        assert before == after
