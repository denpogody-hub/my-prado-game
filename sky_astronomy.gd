extends WorldEnvironment

@export var latitude: float = 60.2092
@export var longitude: float = 151.0939

var sky_mat: ShaderMaterial

func _ready() -> void:
	if environment == null:
		environment = Environment.new()
	if environment.sky == null:
		environment.sky = Sky.new()
	environment.background_mode = Environment.BG_SKY
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY

	var sh := Shader.new()
	sh.code = """
	shader_type sky;
	uniform float day_factor : hint_range(0.0, 1.0) = 1.0;
	uniform float clouds : hint_range(0.0, 1.0) = 0.0;
	uniform float spin = 0.0;

	float hash(vec3 p) {
		p = fract(p * 0.3183099 + 0.1);
		p *= 17.0;
		return fract(p.x * p.y * p.z * (p.x + p.y + p.z));
	}

	float sky_wave(vec2 p) {
		float a = sin(p.x * 1.13 + p.y * 0.87) * 0.5 + 0.5;
		float b = sin(-p.x * 0.79 + p.y * 1.31 + 1.9) * 0.5 + 0.5;
		float c = sin(p.x * 0.41 - p.y * 1.49 + 4.1) * 0.5 + 0.5;
		return (a + b + c) / 3.0;
	}

	float sky_fbm(vec2 p) {
		float v = sky_wave(p) * 0.50;
		v += sky_wave(mat2(vec2(0.8, -0.6), vec2(0.6, 0.8)) * p * 2.11 + vec2(3.7, 1.4)) * 0.28;
		v += sky_wave(mat2(vec2(0.36, 0.93), vec2(-0.93, 0.36)) * p * 4.37 + vec2(9.1, 5.2)) * 0.14;
		v += sky_wave(mat2(vec2(-0.71, -0.70), vec2(0.70, -0.71)) * p * 8.63 + vec2(2.3, 7.8)) * 0.08;
		return v;
	}

	void sky() {
		vec3 d = normalize(EYEDIR);
		float h = clamp(d.y, 0.0, 1.0);

		vec3 day_horizon = vec3(0.66, 0.74, 0.80);
		vec3 day_zenith = vec3(0.28, 0.45, 0.66);
		vec3 day_sky = mix(day_horizon, day_zenith, pow(h, 0.58));

		vec3 night_sky = mix(vec3(0.03, 0.05, 0.12), vec3(0.005, 0.01, 0.03), pow(h, 0.5));
		vec3 col = mix(night_sky, day_sky, day_factor);

		float sun_dot = max(dot(d, normalize(LIGHT0_DIRECTION)), 0.0);
		float sun_halo = pow(sun_dot, 18.0) * 0.18 + pow(sun_dot, 160.0) * 0.32;
		float sun_disc = smoothstep(0.9988, 0.9995, sun_dot) * 0.85;
		vec3 sun_tint = vec3(0.98, 0.94, 0.84);
		col += sun_tint * (sun_halo + sun_disc) * day_factor * (1.0 - clouds * 0.78);

		if (d.y > 0.01) {
			vec2 cloud_uv = (d.xz / (d.y + 0.26)) * 1.15 + vec2(TIME * 0.004, TIME * 0.0018);
			float layer = sky_fbm(cloud_uv);
			float fine = sky_fbm(cloud_uv * 3.4 + vec2(5.2, 2.7));
			float cover = mix(0.62, 0.24, clouds);
			float mask = smoothstep(cover, cover + 0.24, layer * 0.78 + fine * 0.22) * smoothstep(0.01, 0.14, d.y);
			float shade = smoothstep(0.32, 0.78, fine);
			vec3 day_cloud = mix(vec3(0.56, 0.60, 0.65), vec3(0.82, 0.84, 0.85), shade);
			day_cloud += sun_tint * pow(sun_dot, 8.0) * 0.10 * (1.0 - clouds * 0.5);
			vec3 night_cloud = mix(vec3(0.05, 0.07, 0.11), vec3(0.11, 0.13, 0.18), shade);
			vec3 cloud_col = mix(night_cloud, day_cloud, day_factor);
			col = mix(col, cloud_col, mask * mix(0.48, 0.86, clouds));
		}

		float grain = (sky_wave(d.xz * 48.0 + vec2(d.y * 31.0)) - 0.5) * 0.018;
		col = clamp(col + vec3(grain) * day_factor, vec3(0.0), vec3(1.2));

		float night_mask = (1.0 - day_factor) * smoothstep(-0.02, 0.08, d.y) * (1.0 - clouds * 0.85);
		if (night_mask > 0.01) {
			float tilt = radians(90.0 - 60.2);
			vec3 rot_d = vec3(
				d.x,
				d.y * cos(tilt) - d.z * sin(tilt),
				d.y * sin(tilt) + d.z * cos(tilt)
			);
			float ca = cos(spin);
			float sa = sin(spin);
			vec3 star_dir = vec3(rot_d.x * ca - rot_d.z * sa, rot_d.y, rot_d.x * sa + rot_d.z * ca);

			vec3 cell = floor(star_dir * 130.0);
			float r = hash(cell);
			if (r > 0.965) {
				vec3 center = normalize(cell + 0.5);
				float dist = distance(star_dir, center) * 130.0;
				float twinkle = 0.7 + 0.3 * sin(TIME * (2.0 + r * 5.0) + r * 40.0);
				float brightness = smoothstep(0.55, 0.05, dist) * ((r - 0.965) / 0.035) * twinkle;
				vec3 star_color = mix(vec3(0.85, 0.92, 1.0), vec3(1.0, 0.92, 0.78), fract(r * 19.0));
				col += star_color * brightness * 2.5 * night_mask;
			}
		}
		COLOR = col;
	}
	"""
	sky_mat = ShaderMaterial.new()
	sky_mat.shader = sh
	environment.sky.sky_material = sky_mat
	_update_spin()

func _process(_delta: float) -> void:
	_update_spin()

func _update_spin() -> void:
	if sky_mat:
		var t: float = Time.get_unix_time_from_system() * 0.0000727 + deg_to_rad(longitude)
		sky_mat.set_shader_parameter("spin", t)
