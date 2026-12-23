#version 450
layout(location = 0) out vec4 color;

// firstVertex selects red or green at either depth; each draw has three vertices.
const vec2 xy[3] = vec2[](vec2(-12, 8), vec2(12, 8), vec2(0, 56));
void main() {
    int triangle = gl_VertexIndex / 3;
    bool green = (triangle & 1) != 0;
    vec2 pixel = xy[gl_VertexIndex % 3] + vec2(green ? 38 : 26, 0);
    gl_Position = vec4(pixel / 32.0 - 1.0, triangle < 2 ? 0.25 : 0.75, 1.0);
    color = green ? vec4(0, 1, 0, 1) : vec4(1, 0, 0, 1);
}
