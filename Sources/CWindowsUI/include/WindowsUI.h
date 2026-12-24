#pragma once
#include <stdbool.h>
#include <stdint.h>

// The window, tray icon and notifications of AgentScope for Windows. They run on a thread of their own
// and show the pages of the local server, so Swift only pushes the state of the icon.
// Strings are UTF-16 and copied.
#ifdef __cplusplus
extern "C" {
#endif

enum { AS_DOT_NONE = 0, AS_DOT_YOUR_TURN = 1, AS_DOT_FAILED = 2, AS_DOT_NEEDS_YOU = 3 };

typedef struct {
    const uint16_t *url;         // "http://127.0.0.1:47615/"
    const uint16_t *data_folder; // window position and browser data
    bool show_window;            // false: start in the tray
    bool notify_finished;        // initial state of the menu item
    void (*on_notify_finished)(bool enabled); // called on the UI thread
    void (*on_quit)(void);                    // called on the UI thread
} as_ui_options;

/// Shows the window of an AgentScope that is already running. False when there is none.
bool as_ui_activate_existing(void);
void as_ui_start(const as_ui_options *options);
void as_ui_update(int32_t active, int32_t dot, const uint16_t *tooltip);
/// Clicking the notification opens the window at `session`.
void as_ui_notify(const uint16_t *title, const uint16_t *body, const uint16_t *session, bool urgent);
void as_ui_error(const uint16_t *message);

#ifdef __cplusplus
}
#endif
