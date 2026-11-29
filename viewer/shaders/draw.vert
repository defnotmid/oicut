#version 300 es
// Everything the viewer draws is triangles in pixels, pulled by gl_VertexID
// (which includes the draw's first vertex) and coloured by a texture: the
// video frame, or the font atlas, whose white patch fills shapes.
struct Vertex {
	vec2 pos; // pixels from the target's top left
	vec2 uv;
	vec4 color; // premultiplied
};

push Draw {
	readonly Vertex* verts;
	vec2 target; // the target's size in pixels
	texture2D tex;
	sampler smp;
} draw;

out vec2 v_uv;
out vec4 v_color;

void main() {
	vec2 at = draw.verts[gl_VertexID].pos / draw.target;
	v_uv = draw.verts[gl_VertexID].uv;
	v_color = draw.verts[gl_VertexID].color;
	gl_Position = vec4(at.x * 2.0 - 1.0, 1.0 - at.y * 2.0, 0.0, 1.0);
}
