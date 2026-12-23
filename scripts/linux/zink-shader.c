// Fedora 45 aarch64 guest: offscreen OpenGL only, not desktop or scanout.
// dnf install gcc libglvnd-devel mesa-libEGL mesa-vulkan-drivers vulkan-loader
// gcc -Wall -Wextra -Werror zink-shader.c -lEGL -lGL -o zink-shader
// export VK_DRIVER_FILES=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
// timeout 30 env EGL_PLATFORM=surfaceless MESA_LOADER_DRIVER_OVERRIDE=zink ./zink-shader
#define _GNU_SOURCE
#define GL_GLEXT_PROTOTYPES
#include <EGL/egl.h>
#include <GL/gl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define CHECK_EGL(call) do { if (!(call)) { \
    fprintf(stderr, "%s failed: EGL 0x%x\n", #call, eglGetError()); exit(1); } } while (0)

enum { SIZE = 64 };

static void attach(GLuint program, GLenum type, const char *source) {
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLint ok = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[1024] = {0};
        glGetShaderInfoLog(shader, sizeof(log), NULL, log);
        fprintf(stderr, "%s shader failed: %s\n", type == GL_VERTEX_SHADER ? "Vertex" : "Fragment", log);
        exit(1);
    }
    glAttachShader(program, shader);
    glDeleteShader(shader);
}

static void triangle(int cx, int green) {
    // MoltenVK failed to compile Zink's uniform buffer access. Exercise
    // pixel-space positions and interpolated RGB vertex attributes instead.
    const GLfloat r = 1 - green, g = green;
    const GLfloat vertices[][5] = {
        {cx - 12, 8, r, g, 0},
        {cx + 12, 8, r, g, 0},
        {cx,     56, r, g, 1},
    };
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, sizeof(vertices[0]), vertices);
    glVertexAttribPointer(1, 3, GL_FLOAT, GL_FALSE, sizeof(vertices[0]), &vertices[0][2]);
    glDrawArrays(GL_TRIANGLES, 0, 3);
}

static void frame(int index, int cx, GLint offset) {
    const GLubyte clear[] = {0, 0, index ? 0 : 255, 255};
    glClearColor(0, 0, index ? 0 : 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    // In the uniform exercise only the shader offset changes, never the vertices or colors.
    if (offset >= 0) glUniform1f(offset, (float)(cx - 32));
    triangle(offset >= 0 ? 32 : cx, index);

    GLubyte pixels[SIZE][SIZE][4] = {0};
    glReadPixels(0, 0, SIZE, SIZE, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    GLenum error = glGetError();
    if (error != GL_NO_ERROR) {
        fprintf(stderr, "Frame %d: GL error 0x%x\n", index, error);
        exit(1);
    }
    // Base (cx +/- 12, 8), apex (cx, 56). Test doubled pixel centers
    // against both slopes; no center lands on an edge.
    for (int y = 0; y < SIZE; ++y) {
        // Interpolated blue crosses 0.5 halfway from the base to the apex.
        const GLubyte fill[] = {index ? 0 : 255, index ? 255 : 0, y >= 32 ? 255 : 0, 255};
        for (int x = 0; x < SIZE; ++x) {
            int dx = abs(2 * x + 1 - 2 * cx);
            int inside = y >= 8 && 4 * dx + 2 * y + 1 < 112;
            const GLubyte *expected = inside ? fill : clear;
            const GLubyte *p = pixels[y][x];
            if (memcmp(p, expected, 4)) {
                fprintf(stderr, "Frame %d (%d,%d): expected %s, got RGBA %u %u %u %u\n",
                        index, x, y, inside ? "triangle" : "clear", p[0], p[1], p[2], p[3]);
                exit(1);
            }
        }
    }
}

static void depth_frame(int enabled) {
    if (enabled) glEnable(GL_DEPTH_TEST);
    else glDisable(GL_DEPTH_TEST);
    glDepthFunc(GL_LESS);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);

    // The shader emits z=0. Map red to window depth 0.25, green to 0.75.
    // Draw near first on the left and far first on the right: neither
    // first-wins nor last-wins can produce the correct depth-tested pair.
    glDepthRange(0, 0.5);
    triangle(16, 0);
    glDepthRange(0.5, 1);
    triangle(16, 1);
    triangle(48, 1);
    glDepthRange(0, 0.5);
    triangle(48, 0);

    // Both samples are inside the lower half, where blue is zero.
    for (int x = 16; x <= 48; x += 32) {
        int green = !enabled && x == 16;
        const GLubyte expected[] = {green ? 0 : 255, green ? 255 : 0, 0, 255};
        GLubyte p[4] = {0};
        glReadPixels(x, 16, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, p);
        GLenum error = glGetError();
        if (error != GL_NO_ERROR || memcmp(p, expected, 4)) {
            fprintf(stderr, "Depth %s (%d,16): expected %s, got RGBA %u %u %u %u, GL error 0x%x\n",
                    enabled ? "on" : "off", x, green ? "green" : "red", p[0], p[1], p[2], p[3], error);
            exit(1);
        }
    }
}

int main(void) {
    const char *uniform = getenv("BRIDGEVM_LINUX_ZINK_UNIFORM");
    int check_uniform = uniform && !strcmp(uniform, "1");
    const char *depth = getenv("BRIDGEVM_LINUX_ZINK_DEPTH");
    int check_depth = depth && !strcmp(depth, "1");
    EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    CHECK_EGL(display != EGL_NO_DISPLAY);
    CHECK_EGL(eglInitialize(display, NULL, NULL));
    CHECK_EGL(eglBindAPI(EGL_OPENGL_API));
    const EGLint attrs[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_DEPTH_SIZE, check_depth ? 16 : 0, EGL_NONE
    };
    EGLConfig config;
    EGLint count;
    CHECK_EGL(eglChooseConfig(display, attrs, &config, 1, &count));
    if (!count) {
        fprintf(stderr, "No OpenGL RGBA8 pbuffer config%s\n", check_depth ? " with depth" : "");
        return 1;
    }
    const EGLint size[] = {EGL_WIDTH, SIZE, EGL_HEIGHT, SIZE, EGL_NONE};
    EGLSurface surface = eglCreatePbufferSurface(display, config, size);
    CHECK_EGL(surface != EGL_NO_SURFACE);
    EGLContext context = eglCreateContext(display, config, EGL_NO_CONTEXT, NULL);
    CHECK_EGL(context != EGL_NO_CONTEXT);
    CHECK_EGL(eglMakeCurrent(display, surface, surface, context));

    const char *renderer = (const char *)glGetString(GL_RENDERER);
    fprintf(stderr, "GL_RENDERER: %s\n", renderer ? renderer : "(none)");
    if (!renderer || strncasecmp(renderer, "zink ", 5) || !strcasestr(renderer, "Venus") ||
        !strcasestr(renderer, "Apple") || strcasestr(renderer, "llvmpipe") ||
        strcasestr(renderer, "softpipe") || strcasestr(renderer, "lavapipe") ||
        strcasestr(renderer, "swiftshader")) {
        fprintf(stderr, "Expected Zink on Mesa Venus on an Apple GPU\n");
        return 1;
    }

    // Desktop GL lets us avoid Zink's generated geometry shader for last
    // provoking vertex emulation, which failed to compile on MoltenVK.
    glProvokingVertex(GL_FIRST_VERTEX_CONVENTION);
    GLint mode = 0;
    glGetIntegerv(GL_PROVOKING_VERTEX, &mode);
    if (mode != GL_FIRST_VERTEX_CONVENTION) {
        fprintf(stderr, "Cannot select first provoking vertex\n");
        return 1;
    }
    GLuint program = glCreateProgram();
    attach(program, GL_VERTEX_SHADER, check_uniform ?
           "#version 120\n"
           "attribute vec2 position; attribute vec3 color; varying vec3 rgb; uniform float offset;"
           "void main() { gl_Position = vec4((position + vec2(offset, 0.0)) / 32.0 - 1.0, 0.0, 1.0); rgb = color; }" :
           "#version 120\n"
           "attribute vec2 position; attribute vec3 color; varying vec3 rgb;"
           "void main() { gl_Position = vec4(position / 32.0 - 1.0, 0.0, 1.0); rgb = color; }");
    attach(program, GL_FRAGMENT_SHADER,
           "#version 120\n"
           "varying vec3 rgb;"
           "void main() { gl_FragColor = vec4(step(0.5, rgb), 1.0); }");
    glBindAttribLocation(program, 0, "position");
    glBindAttribLocation(program, 1, "color");
    glLinkProgram(program);
    GLint ok = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[1024] = {0};
        glGetProgramInfoLog(program, sizeof(log), NULL, log);
        fprintf(stderr, "Shader link failed: %s\n", log);
        return 1;
    }
    glUseProgram(program);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glViewport(0, 0, SIZE, SIZE);
    glDisable(GL_DITHER);
    frame(0, 16, -1);
    frame(1, 48, -1);
    if (check_uniform) {
        GLint offset = glGetUniformLocation(program, "offset");
        if (offset < 0) {
            fprintf(stderr, "Vertex offset uniform is not active\n");
            return 1;
        }
        const int centers[] = {16, 24, 32, 40, 48, 16};
        for (size_t i = 0; i < sizeof(centers) / sizeof(centers[0]); ++i)
            frame(0, centers[i], offset);
        glUniform1f(offset, 0.0f);
    }
    if (check_depth) {
        depth_frame(0);
        depth_frame(1);
    }

    glDeleteProgram(program);
    CHECK_EGL(eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT));
    CHECK_EGL(eglDestroyContext(display, context));
    CHECK_EGL(eglDestroySurface(display, surface));
    CHECK_EGL(eglTerminate(display));
    puts("Zink: verified two offscreen GL shader frames");
    if (check_depth) puts("Zink: verified depth occlusion and disabled control");
    if (check_uniform) puts("Zink: verified six uniform-driven GL frames (24576 pixels)");
    return 0;
}
