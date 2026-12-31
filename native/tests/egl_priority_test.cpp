#include "util/egl/create_shared_egl_context.hpp"
#include <cassert>
#include <cstdarg>
#include <cstdio>
#include <cstring>

extern "C" {
#include <wlr/render/egl.h>
#include <wlr/util/log.h>
}

// Exercise the production helper with a driver that can downgrade, reject
// or decline to report the priority. No display or GPU is required.
static char parent, child;
static const char* extensions;
static int attempts, queries, destroys, reject;
static bool wrap = true, expect_priority;
static EGLint effective = EGL_CONTEXT_PRIORITY_HIGH_IMG;
static char message[512];

extern "C" {
void _wlr_log(wlr_log_importance, const char* format, ...) {
	va_list args;
	va_start(args, format);
	vsnprintf(message, sizeof(message), format, args);
	va_end(args);
}
EGLDisplay wlr_egl_get_display(wlr_egl*) { return &parent; }
EGLContext wlr_egl_get_context(wlr_egl*) { return &parent; }
const char* eglQueryString(EGLDisplay, EGLint name) {
	assert(name == EGL_EXTENSIONS);
	return extensions;
}
EGLBoolean eglChooseConfig(EGLDisplay, const EGLint*, EGLConfig* config, EGLint, EGLint* count) {
	*config = &parent;
	*count = 1;
	return EGL_TRUE;
}
EGLContext eglCreateContext(EGLDisplay display, EGLConfig config, EGLContext shared, const EGLint* attrs) {
	assert(display == &parent && config == &parent && shared == &parent);
	assert(attrs[0] == EGL_CONTEXT_CLIENT_VERSION && attrs[1] == 2);
	assert(attrs[2] == EGL_CONTEXT_OPENGL_RESET_NOTIFICATION_STRATEGY_EXT);
	assert(attrs[3] == EGL_LOSE_CONTEXT_ON_RESET_EXT);
	if (expect_priority && !attempts) {
		assert(attrs[4] == EGL_CONTEXT_PRIORITY_LEVEL_IMG && attrs[5] == EGL_CONTEXT_PRIORITY_HIGH_IMG);
		assert(attrs[6] == EGL_NONE);
	} else {
		assert(attrs[4] == EGL_NONE);
	}
	return ++attempts <= reject ? EGL_NO_CONTEXT : &child;
}
EGLint eglGetError() { return EGL_BAD_ATTRIBUTE; }
EGLBoolean eglQueryContext(EGLDisplay, EGLContext context, EGLint key, EGLint* value) {
	assert(context == &child || context == &parent);
	assert(key == EGL_CONTEXT_PRIORITY_LEVEL_IMG);
	++queries;
	*value = effective;
	return effective != EGL_NONE;
}
wlr_egl* wlr_egl_create_with_context(EGLDisplay, EGLContext context) {
	assert(context == &child);
	return wrap ? reinterpret_cast<wlr_egl*>(&child) : nullptr;
}
EGLBoolean eglDestroyContext(EGLDisplay, EGLContext context) {
	assert(context == &child);
	++destroys;
	return EGL_TRUE;
}
}

int main() {
	auto* main = reinterpret_cast<wlr_egl*>(&parent);
	auto create = [&] {
		attempts = queries = 0;
		return create_shared_egl_context(main, "test");
	};
	extensions = "EGL_EXT_create_context_robustness EGL_IMG_context_priority_extra";
	assert(create() && attempts == 1 && !queries && strstr(message, "unsupported"));
	extensions = "EGL_IMG_context_priority EGL_EXT_create_context_robustness";
	expect_priority = true;
	log_renderer_egl_priority(main);
	assert(queries == 1 && strstr(message, "wlroots requested=high effective=high"));
	assert(create() && attempts == 1 && queries == 1 && strstr(message, "effective=high"));
	effective = EGL_CONTEXT_PRIORITY_MEDIUM_IMG;
	assert(create() && attempts == 1 && strstr(message, "effective=medium"));
	reject = 1;
	assert(create() && attempts == 2 && queries == 1 && strstr(message, "default (retry)"));
	reject = 2;
	assert(!create() && attempts == 2 && !queries && !destroys);
	reject = 0;
	effective = EGL_NONE;
	assert(create() && attempts == 1 && strstr(message, "unknown"));
	wrap = false;
	assert(!create() && destroys == 1);
}
