#include <metal_stdlib>
using namespace metal;

// GLSL semantics: x - y * floor(x / y) (Metal's fmod truncates).
template<typename T, typename U> __attribute__((always_inline)) inline T oksl_mod(T x, U y) { return x - y * floor(x / y); }

template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_comp_mult(matrix<float, C, R> a, matrix<float, C, R> b) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] * b[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_comp_div(matrix<float, C, R> a, matrix<float, C, R> b) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] / b[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_add_s(matrix<float, C, R> a, float s) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] + s;
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_sub_s(matrix<float, C, R> a, float s) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] - s;
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_s_sub(float s, matrix<float, C, R> a) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = s - a[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_div_s(matrix<float, C, R> a, float s) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] / s;
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_s_div(float s, matrix<float, C, R> a) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = s / a[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline bool oksl_meq(matrix<float, C, R> a, matrix<float, C, R> b) {
	for (int i = 0; i < C; i++) if (any(a[i] != b[i])) return false;
	return true;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_outer(vec<float, R> c, vec<float, C> r) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = c * r[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_diag(float s) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) for (int j = 0; j < R; j++) m[i][j] = i == j ? s : 0.0f;
	return m;
}
template<int C, int R, int C2, int R2> __attribute__((always_inline)) inline matrix<float, C, R> oksl_resize(matrix<float, C2, R2> a) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) for (int j = 0; j < R; j++) m[i][j] = (i < C2 && j < R2) ? a[i][j] : (i == j ? 1.0f : 0.0f);
	return m;
}
__attribute__((always_inline)) inline float2x2 oksl_inverse(float2x2 m) {
	float d = 1.0f / determinant(m);
	return float2x2(float2(m[1][1], -m[0][1]) * d, float2(-m[1][0], m[0][0]) * d);
}
__attribute__((always_inline)) inline float3x3 oksl_inverse(float3x3 m) {
	float3 a = m[0], b = m[1], c = m[2];
	float3 r0 = cross(b, c), r1 = cross(c, a), r2 = cross(a, b);
	float d = 1.0f / dot(a, r0);
	return transpose(float3x3(r0, r1, r2)) * d;
}
__attribute__((always_inline)) inline float4x4 oksl_inverse(float4x4 m) {
	float4x4 r;
	float d = 0.0f;
	for (int c = 0; c < 4; c++) for (int k = 0; k < 4; k++) {
		float s[9]; int n = 0;
		for (int cc = 0; cc < 4; cc++) { if (cc == k) continue; for (int rr = 0; rr < 4; rr++) { if (rr == c) continue; s[n++] = m[cc][rr]; } }
		float det3 = s[0] * (s[4] * s[8] - s[7] * s[5]) - s[3] * (s[1] * s[8] - s[7] * s[2]) + s[6] * (s[1] * s[5] - s[4] * s[2]);
		r[c][k] = ((c + k) % 2 == 0 ? 1.0f : -1.0f) * det3;
	}
	for (int i = 0; i < 4; i++) d += m[0][i] * r[i][0];
	return r * (1.0f / d);
}

struct ok_Vertex {
	float2 ok_pos;
	float2 ok_uv;
	float4 ok_color;
};

struct oksl_push_Vertex {
	packed_float2 ok_pos;
	packed_float2 ok_uv;
	packed_float4 ok_color;
};
static_assert(sizeof(oksl_push_Vertex) == 32, "");
static_assert(alignof(oksl_push_Vertex) == 4, "");
static_assert(__builtin_offsetof(oksl_push_Vertex, ok_pos) == 0, "");
static_assert(__builtin_offsetof(oksl_push_Vertex, ok_uv) == 8, "");
static_assert(__builtin_offsetof(oksl_push_Vertex, ok_color) == 16, "");
__attribute__((always_inline)) inline ok_Vertex oksl_unpack_Vertex(const device oksl_push_Vertex& p) {
	return ok_Vertex{float2(p.ok_pos), float2(p.ok_uv), float4(p.ok_color)};
}

struct ok_Draw {
	const device oksl_push_Vertex* ok_verts;
	packed_float2 ok_target;
	uint ok_tex;
	uint ok_smp;
};
static_assert(sizeof(ok_Draw) == 24, "");
static_assert(alignof(ok_Draw) == 8, "");
static_assert(__builtin_offsetof(ok_Draw, ok_verts) == 0, "");
static_assert(__builtin_offsetof(ok_Draw, ok_target) == 8, "");
static_assert(__builtin_offsetof(ok_Draw, ok_tex) == 16, "");
static_assert(__builtin_offsetof(ok_Draw, ok_smp) == 20, "");


struct Oksl_Globals {
	int in_gl_VertexID;
	float4 out_gl_Position;
	float2 out_v_uv;
	float4 out_v_color;
	int _unused;
};

__attribute__((always_inline)) inline void ok_main(constant ok_Draw& u, thread Oksl_Globals& g) {
	uint _t0 = {};
	uint _t1 = {};
	uint _t2 = {};
	float2 ok_at = (((_t0 = uint(g.in_gl_VertexID)), float2(u.ok_verts[_t0].ok_pos)) / float2(u.ok_target));
	(g.out_v_uv = ((_t1 = uint(g.in_gl_VertexID)), float2(u.ok_verts[_t1].ok_uv)));
	(g.out_v_color = ((_t2 = uint(g.in_gl_VertexID)), float4(u.ok_verts[_t2].ok_color)));
	(g.out_gl_Position = float4(((ok_at.x * 2.0f) - 1.0f), (1.0f - (ok_at.y * 2.0f)), 0.0f, 1.0f));
}

struct Oksl_In {
};

struct Oksl_Out {
	float4 out_gl_Position [[position]];
	float2 out_v_uv [[user(locn0)]];
	float4 out_v_color [[user(locn1)]];
};

vertex Oksl_Out oksl_main(uint oksl_vertex_id [[vertex_id]], constant ok_Draw& u [[buffer(0)]]) {
	Oksl_Globals g = {};
	g.in_gl_VertexID = int(oksl_vertex_id);
	ok_main(u, g);
	Oksl_Out oksl_out;
	oksl_out.out_gl_Position = g.out_gl_Position;
	oksl_out.out_v_uv = g.out_v_uv;
	oksl_out.out_v_color = g.out_v_color;
	return oksl_out;
}
