"""One physical, exactly equal static paint mesh for two distant LODs.

ADR-0029 permits no approximation or budget subtraction. The original two
generated native instances must compare exactly before the second is removed.
"""
import copy
import json

KEY = 'shared_lod_levels'
SELECTOR = 'shared_static_lower40'
POLICY = {'schema': 'exact-shared-static-lower40.v1', 'levels': [1, 2],
          'group': 'Visual_LOD_Material_Paint_BoundaryRemainder',
          'parent': 'AssetRoot', 'material': 'Material_Paint'}
IDENTITY = [[1.0 if i == j else 0.0 for j in range(4)] for i in range(4)]
FORBIDDEN = {'LOD0_FrontBumper', 'LOD0_FrontFender_L', 'LOD0_FrontFender_R'}


def require(condition, message):
    if not condition:
        raise ValueError('Shared static LOD: ' + message)


def levels(value):
    if hasattr(value, 'to_list'):
        value = value.to_list()
    require(type(value) is list and len(value) == 2 and
            all(type(item) is int for item in value) and value == [1, 2],
            'declaration must be exactly integral [1,2]')
    return (1, 2)


def candidate_name(name, level):
    return (name.startswith('LOD' + str(level) + '_Batch_') and
            name.endswith('_Visual_LOD' + str(level) + '_Material_Paint_BoundaryRemainder'))


def _static(obj):
    require(obj.type == 'MESH' and obj.data is not None, 'real mesh required')
    require(not obj.modifiers and not obj.constraints and obj.animation_data is None
            and obj.data.animation_data is None and obj.data.shape_keys is None
            and not obj.vertex_groups, 'animated, constrained or modified mesh')
    require(len(obj.material_slots) == len(obj.data.materials) == 1,
            'one static paint material slot required')
    material = obj.data.materials[0]
    require(material is not None and material.name == POLICY['material'] and
            obj.material_slots[0].link == 'DATA' and
            obj.material_slots[0].material == material and
            all(p.material_index == 0 for p in obj.data.polygons),
            'paint slot identity/link/material mismatch')
    require(material.animation_data is None and (material.node_tree is None or
            material.node_tree.animation_data is None), 'animated paint material')
    parent = obj.parent
    require(parent is not None, 'missing static parent')
    while parent is not None:
        require(parent.type == 'EMPTY' and not parent.constraints and
                parent.animation_data is None, 'moving parent chain')
        require([list(row) for row in parent.matrix_world] == IDENTITY,
                'nonidentity static parent frame')
        parent = parent.parent
    for matrix in (obj.matrix_basis, obj.matrix_parent_inverse, obj.matrix_world):
        require([list(row) for row in matrix] == IDENTITY, 'nonidentity mesh frame')


def declaration(obj, entry=None, *, original_members=False):
    if KEY not in obj:
        require(entry is None or KEY not in entry, 'entry declares a missing live role')
        return None
    levels(obj[KEY])
    _static(obj)
    require(candidate_name(obj.name, 1) and type(obj.get('lod_index')) is int and
            obj['lod_index'] == 1 and obj.parent.name == POLICY['parent'],
            'shared member name/storage level/static parent mismatch')
    sources = json.loads(obj.get('source_components', 'null'))
    require(type(sources) is list and bool(sources)
            and all(type(name) is str and name.startswith('LOD0_') for name in sources)
            and len(set(sources)) == len(sources)
            and not FORBIDDEN.intersection(sources), 'shared source-member domain')
    if original_members:
        import bpy
        for name in sources:
            source = bpy.data.objects.get(name)
            require(source is not None and source.type == 'MESH' and source.parent is not None
                    and source.parent.name == 'Visual_LOD0'
                    and source.animation_data is None and not source.constraints,
                    'shared source member is not static: ' + name)
    if entry is not None:
        levels(entry.get(KEY))
        require(entry.get('batch') == obj.name and entry.get('parent') == POLICY['parent']
                and entry.get('lod') == 1 and entry.get('material') == POLICY['material'],
                'shared construction identity mismatch')
    return (1, 2)


def _attributes(mesh):
    result = {}
    for attribute in mesh.attributes:
        values = []
        for item in attribute.data:
            row = {}
            for prop in item.bl_rna.properties:
                if prop.identifier == 'rna_type' or prop.type not in (
                        'BOOLEAN', 'INT', 'FLOAT', 'STRING', 'ENUM'):
                    continue
                value = getattr(item, prop.identifier)
                row[prop.identifier] = list(value) if getattr(prop, 'is_array', False) else (
                    sorted(value) if isinstance(value, set) else value)
            values.append(row)
        result[attribute.name] = {'type': attribute.data_type, 'domain': attribute.domain,
                                  'values': values}
    return result


def capture(obj, *, hook, geometry, api, material_capture):
    """Capture native response, excluding only the declared LOD identities."""
    _static(obj)
    raw = hook.raw_fields(obj)
    raw.pop('parent')
    evaluated = hook.evaluated_row(obj, geometry)
    evaluated.pop('name')
    evaluated.pop('parent')
    properties = {key: api.json_property(value) for key, value in obj.items()
                  if key not in ('lod_index', KEY)}
    return {'raw': raw, 'evaluated': evaluated, 'properties': properties,
        'mesh_properties': {key: api.json_property(value) for key, value in obj.data.items()},
        'attributes': _attributes(obj.data), 'material': material_capture(obj.data),
        'material_links': [[slot.link, slot.material.name] for slot in obj.material_slots],
        'uv_selection': {'active_index': obj.data.uv_layers.active_index,
            'layers': [[layer.name, layer.active_render, layer.active_clone] for layer in obj.data.uv_layers]},
        'object_response': {name: list(obj.color) if name == 'color' else api.json_property(getattr(obj, name)) for name in (
            'color', 'pass_index', 'hide_render', 'hide_viewport', 'visible_camera',
            'visible_diffuse', 'visible_glossy', 'visible_transmission',
            'visible_volume_scatter', 'visible_shadow', 'is_shadow_catcher')},
        'hide_set': obj.hide_get(), 'rotation_mode': obj.rotation_mode,
        'collections': sorted(collection.name for collection in obj.users_collection)}


def comparable_entry(entry):
    """Normalize only per-level construction names, never fields or ranges."""
    value = copy.deepcopy(entry)
    for key in ('batch', 'lod', 'parent', 'prior_batch', 'prior_entry_digest', KEY):
        value.pop(key, None)
    for component in value.get('components', []):
        if 'private_component_name' in component:
            component['private_component_name'] = component['private_component_name'].replace(
                'LOD2_', 'LOD1_')
    return value


def inspect_pair(collection, lower, entries, *, hook, geometry, api, material_capture):
    """Read-only preflight; no mutation occurs until every pair guard passes."""
    import bpy
    by_name = {entry['batch']: entry for entry in entries}
    require(len(by_name) == len(entries) == len(lower), 'complete entry inventory required')
    require(not any(KEY in obj for obj in bpy.data.objects), 'pre-existing shared declaration')
    pair = []
    for level in (1, 2):
        matches = [obj for obj in lower if candidate_name(obj.name, level)]
        require(len(matches) == 1, 'one freshly generated boundary remainder per level required')
        obj = matches[0]
        require(obj.parent is not None and obj.parent.name == 'Visual_LOD' + str(level)
                and type(obj.get('lod_index')) is int and obj['lod_index'] == level and obj.name in by_name,
                'unexpected pre-consolidation parent or level')
        require(not FORBIDDEN.intersection(json.loads(obj['source_components'])),
                'protected front member cannot be shared')
        pair.append(obj)
    first, second = pair
    before = [capture(obj, hook=hook, geometry=geometry, api=api,
                      material_capture=material_capture) for obj in pair]
    require(before[0] == before[1], 'fresh complete native fields differ')
    old_entries = [copy.deepcopy(by_name[obj.name]) for obj in pair]
    require(comparable_entry(old_entries[0]) == comparable_entry(old_entries[1]),
            'complete component ranges/construction differ')
    require(first.data.materials[0] == second.data.materials[0], 'paint datablock identity differs')
    before_hashes = {obj.name: hook.digest(hook.raw_fields(obj)) for obj in pair}
    return pair, before[0], old_entries, before_hashes


def apply(collection, lower, entries, *, hook, geometry, api, material_capture):
    import bpy
    pair, common, old_entries, before_hashes = inspect_pair(collection, lower, entries,
        hook=hook, geometry=geometry, api=api, material_capture=material_capture)
    first, second = pair
    names = [obj.name for obj in pair]
    first.parent = bpy.data.objects[POLICY['parent']]
    first[KEY] = [1, 2]
    bpy.context.view_layer.update()
    require(capture(first, hook=hook, geometry=geometry, api=api,
                    material_capture=material_capture) == common,
            'consolidation changed native geometry/response')
    kept_entry = copy.deepcopy(old_entries[0])
    kept_entry.update(parent=POLICY['parent'], shared_lod_levels=[1, 2])
    declaration(first, kept_entry, original_members=True)
    final = [obj for obj in lower if obj != second]
    final_entries = sorted([entry for entry in entries if entry['batch'] not in names]
                           + [kept_entry], key=lambda entry: entry['batch'])
    mesh = second.data
    bpy.data.objects.remove(second, do_unlink=True)
    if mesh.users == 0:
        bpy.data.meshes.remove(mesh)
    bpy.context.scene['lod_construction'] = json.dumps(final_entries, sort_keys=True)
    proof = {'schema': POLICY['schema'], 'policy': copy.deepcopy(POLICY),
        'retained': names[0], 'removed': names[1], 'before_entries': old_entries,
        'before_raw_hashes': before_hashes, 'common_native_fields': common,
        'common_native_fields_sha256': hook.digest(common),
        'physical_triangles_removed': common['evaluated']['counts']['triangles']}
    return final, final_entries, proof


def verify(lower, entries, proof, baseline, *, hook, geometry, api, material_capture):
    import bpy
    require(proof.get('schema') == POLICY['schema'] and proof.get('policy') == POLICY,
            'proof policy mismatch')
    declarations = [obj for obj in bpy.data.objects if KEY in obj]
    require(len(declarations) == 1 and declarations[0] in lower, 'one actual shared mesh required')
    obj = declarations[0]
    entry = next((row for row in entries if row['batch'] == obj.name), None)
    require(entry is not None and proof['retained'] == obj.name and
            proof['removed'] not in bpy.data.objects, 'physical removal/member proof differs')
    declaration(obj, entry, original_members=True)
    current = capture(obj, hook=hook, geometry=geometry, api=api, material_capture=material_capture)
    require(current == proof['common_native_fields'] and
            hook.digest(current) == proof['common_native_fields_sha256'], 'actual common native field differs')
    old_entries = proof['before_entries']
    require(len(old_entries) == 2 and
            [row['batch'] for row in old_entries] == [proof['retained'], proof['removed']] and
            comparable_entry(old_entries[0]) == comparable_entry(old_entries[1]) == comparable_entry(entry),
            'shared component construction differs')
    for level, row in enumerate(old_entries, 1):
        require(candidate_name(row['batch'], level) and row['lod'] == level and
                row['parent'] == 'Visual_LOD' + str(level), 'prior identity differs')
        restored_raw = dict(current['raw'], parent=row['parent'])
        require(hook.digest(restored_raw) == proof['before_raw_hashes'][row['batch']] ==
                baseline['final_after_repair_hashes'][row['batch']],
                'shared fields do not reproduce actual pre-consolidation native baseline')
    triangles = geometry.evaluated_counts(obj)['triangles']
    require(proof['physical_triangles_removed'] == triangles and
            all(row['triangles_after'] == triangles for row in old_entries), 'physical count differs')
    return {'name': obj.name, 'levels': [1, 2], 'physical_instances': 1,
            'triangles': triangles, 'common_native_fields_sha256': hook.digest(current)}
