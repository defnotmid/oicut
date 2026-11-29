#version 300 es
precision highp float;
struct Vertex {
	vec2 pos;
	vec2 uv;
	vec4 color;
};

push Draw {
	readonly Vertex* verts;
	vec2 target;
	texture2D tex;
	sampler smp;
} draw;

in vec2 v_uv;
in vec4 v_color;
out vec4 color;

void main() {
	color = texture(draw.tex, draw.smp, v_uv) * v_color;
}
