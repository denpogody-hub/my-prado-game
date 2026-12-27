extends Node3D

@export var tree_texture: Texture2D = preload("res://larch_tree_0.png")
@export var wind_strength: float = 0.025
@export var wind_speed: float = 1.0

func _ready() -> void:
	_apply_wind_recursive(self)

func _apply_wind_recursive(node: Node) -> void:
	if node is MeshInstance3D:
		var shader := Shader.new()
		shader.code = """
		shader_type spatial;
		render_mode cull_disabled;
		uniform sampler2D tex_albedo : source_color, filter_linear_mipmap_anisotropic;
		uniform float strength = 0.025;
		uniform float speed = 1.0;
		
		void vertex() {
			// Высота точки над землей (у корней VERTEX.y = 0, низ ствола неподвижен)
			float height_factor = clamp(VERTEX.y * 0.25, 0.0, 2.0);
			vec3 world_pos = NODE_POSITION_WORLD;
			
			// Мягкое покачивание дерева и легкая дрожь ветвей
			float main_sway = sin(TIME * speed + world_pos.x * 0.5 + world_pos.z * 0.5) * strength;
			float branch_flutter = sin(TIME * speed * 2.8 + VERTEX.x * 4.0 + VERTEX.y * 3.0) * (strength * 0.25);
			
			VERTEX.x += (main_sway + branch_flutter) * height_factor;
			VERTEX.z += (main_sway * 0.6) * height_factor;
		}
		
		void fragment() {
			vec4 col = texture(tex_albedo, UV);
			ALBEDO = col.rgb;
			ALPHA = col.a;
			ALPHA_SCISSOR_THRESHOLD = 0.45;
			ROUGHNESS = 0.88;
		}
		"""
		var mat := ShaderMaterial.new()
		mat.shader = shader
		mat.set_shader_parameter("tex_albedo", tree_texture)
		mat.set_shader_parameter("strength", wind_strength)
		mat.set_shader_parameter("speed", wind_speed)
		node.material_override = mat
		
	for child in node.get_children():
		_apply_wind_recursive(child)
