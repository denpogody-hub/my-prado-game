extends MultiMeshInstance3D

@export var grass_texture: Texture2D
@export var ground_texture: Texture2D

@export var grass_count: int = 12000
@export var area_size: float = 28.0
@export var grass_size: Vector2 = Vector2(0.35, 0.25)

var grass_shader_mat: ShaderMaterial
var player_node: Node3D

func _ready() -> void:
	player_node = get_parent().find_child("Player", true, false)

	var ground_mesh = get_parent().find_child("MeshInstance3D", true, false)
	if ground_mesh:
		var ground_mat := StandardMaterial3D.new()
		if ground_texture:
			ground_mat.albedo_texture = ground_texture
			ground_mat.uv1_scale = Vector3(15.0, 15.0, 1.0)
		else:
			ground_mat.albedo_color = Color(0.11, 0.16, 0.07)
		ground_mat.roughness = 0.95
		ground_mesh.material_override = ground_mat

	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	
	var angles = [0.0, deg_to_rad(90.0)]
	var hw = grass_size.x / 2.0
	var h = grass_size.y
	
	for angle in angles:
		var dir = Vector3(cos(angle), 0, sin(angle))
		var bl = -dir * hw
		var br =  dir * hw
		var tl = -dir * hw + Vector3(0, h, 0)
		var tr =  dir * hw + Vector3(0, h, 0)
		
		st.set_uv(Vector2(0, 1)); st.add_vertex(bl)
		st.set_uv(Vector2(1, 1)); st.add_vertex(br)
		st.set_uv(Vector2(1, 0)); st.add_vertex(tr)
		
		st.set_uv(Vector2(0, 1)); st.add_vertex(bl)
		st.set_uv(Vector2(1, 0)); st.add_vertex(tr)
		st.set_uv(Vector2(0, 0)); st.add_vertex(tl)

	st.generate_normals()
	var grass_mesh = st.commit()
	var shader := Shader.new()
	shader.code = """
	shader_type spatial;
	render_mode cull_disabled;
	uniform sampler2D tex_albedo : source_color, filter_linear_mipmap_anisotropic;
	uniform vec3 player_pos = vec3(9999.0);
	
	void vertex() {
		vec3 world_pos = MODEL_MATRIX[3].xyz;
		float h_ratio = clamp(1.0 - UV.y, 0.0, 1.0);
		float tip_mask = h_ratio * h_ratio;
		
		// Плавный ветер
		float wave = sin(TIME * 1.6 + world_pos.x * 0.8 + world_pos.z * 0.8) * 0.025;
		VERTEX.x += wave * tip_mask;
		VERTEX.z += wave * 0.5 * tip_mask;
		
		// Деликатное раздвигание кончиков травы в стороны от ног без исчезновения кустика
		vec2 diff = world_pos.xz - player_pos.xz;
		float dist = length(diff);
		float radius = 0.65;
		if (dist < radius && h_ratio > 0.05) {
			float push = smoothstep(radius, 0.15, dist) * tip_mask;
			vec2 push_dir = dist > 0.001 ? normalize(diff) : vec2(1.0, 0.0);
			
			// Сдвигаем верхушки в стороны на 14 см в мировых координатах и слегка пригибаем (на 30%)
			vec2 world_offset = push_dir * push * 0.14;
			VERTEX.x += dot(world_offset, normalize(MODEL_MATRIX[0].xz));
			VERTEX.z += dot(world_offset, normalize(MODEL_MATRIX[2].xz));
			VERTEX.y *= (1.0 - push * 0.32);
		}
	}
	
	void fragment() {
		vec4 col = texture(tex_albedo, UV);
		ALBEDO = col.rgb;
		ALPHA = col.a;
		ALPHA_SCISSOR_THRESHOLD = 0.45;
		ROUGHNESS = 0.9;
	}
	"""
	grass_shader_mat = ShaderMaterial.new()
	grass_shader_mat.shader = shader
	if grass_texture:
		grass_shader_mat.set_shader_parameter("tex_albedo", grass_texture)
	grass_mesh.surface_set_material(0, grass_shader_mat)

	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.mesh = grass_mesh
	mm.instance_count = grass_count
	
	var half = area_size / 2.0
	for i in range(grass_count):
		var pos = Vector3(randf_range(-half, half), 0.1, randf_range(-half, half))
		var basis = Basis().rotated(Vector3.UP, randf_range(0, TAU))
		var s = randf_range(0.7, 1.3)
		basis = basis.scaled(Vector3(s, s, s))
		mm.set_instance_transform(i, Transform3D(basis, pos))

	self.multimesh = mm

func _process(_delta: float) -> void:
	if visible and player_node and grass_shader_mat:
		grass_shader_mat.set_shader_parameter("player_pos", player_node.global_position)
