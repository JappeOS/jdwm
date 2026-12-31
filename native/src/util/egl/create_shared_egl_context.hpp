#pragma once

struct wlr_egl;

void log_renderer_egl_priority(wlr_egl* egl);
wlr_egl* create_shared_egl_context(wlr_egl* egl, const char* role);
