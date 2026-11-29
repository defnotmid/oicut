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


struct Tex2D       { texture2d<float> t; };
struct Tex2DArray  { texture2d_array<float> t; };
struct ITex2D      { texture2d<int> t; };
struct UTex2D      { texture2d<uint> t; };
struct Img2DW      { texture2d<float, access::write> t; };
struct Img2DRW     { texture2d<float, access::read_write> t; };
struct Img2DArrayW { texture2d_array<float, access::write> t; };
struct Img2DArrayRW{ texture2d_array<float, access::read_write> t; };
struct UImg2DRW    { texture2d<uint, access::read_write> t; };
struct IImg2DRW    { texture2d<int, access::read_write> t; };
struct Smp         { sampler s; };

struct Tables {
	constant Tex2D        *tex2d;
	constant Tex2DArray   *tex2d_array;
	constant ITex2D       *itex2d;
	constant UTex2D       *utex2d;
	constant Img2DW       *img2d_w;
	constant Img2DRW      *img2d_rw;
	constant Img2DArrayW  *img2d_array_w;
	constant Img2DArrayRW *img2d_array_rw;
	constant UImg2DRW     *uimg2d_rw;
	constant IImg2DRW     *iimg2d_rw;
};
static_assert(sizeof(Tables) == 80, "");
static_assert(__builtin_offsetof(Tables, tex2d) == 0, "");
static_assert(__builtin_offsetof(Tables, tex2d_array) == 8, "");
static_assert(__builtin_offsetof(Tables, itex2d) == 16, "");
static_assert(__builtin_offsetof(Tables, utex2d) == 24, "");
static_assert(__builtin_offsetof(Tables, img2d_w) == 32, "");
static_assert(__builtin_offsetof(Tables, img2d_rw) == 40, "");
static_assert(__builtin_offsetof(Tables, img2d_array_w) == 48, "");
static_assert(__builtin_offsetof(Tables, img2d_array_rw) == 56, "");
static_assert(__builtin_offsetof(Tables, uimg2d_rw) == 64, "");
static_assert(__builtin_offsetof(Tables, iimg2d_rw) == 72, "");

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
	float2 in_v_uv;
	float4 in_v_color;
	float4 out_color;
	int _unused;
};

__attribute__((always_inline)) inline void ok_main(constant ok_Draw& u, thread Oksl_Globals& g, constant Tables& tables, constant Smp* oksl_smp) {
	(g.out_color = (tables.tex2d[(u.ok_tex) & 0xFFFFu].t.sample(oksl_smp[(u.ok_smp) & 0xFFFFu].s, g.in_v_uv, bias(0.0f)) * g.in_v_color));
}

struct Oksl_In {
	float2 in_v_uv [[user(locn0)]];
	float4 in_v_color [[user(locn1)]];
};

struct Oksl_Out {
	float4 out_color [[color(0)]];
};

fragment Oksl_Out oksl_main(Oksl_In oksl_in [[stage_in]], constant ok_Draw& u [[buffer(0)]], constant Tables& tables [[buffer(1)]], constant Smp* oksl_smp [[buffer(2)]]) {
	Oksl_Globals g = {};
	g.in_v_uv = oksl_in.in_v_uv;
	g.in_v_color = oksl_in.in_v_color;
	ok_main(u, g, tables, oksl_smp);
	Oksl_Out oksl_out;
	oksl_out.out_color = g.out_color;
	return oksl_out;
}
