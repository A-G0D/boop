import Foundation

enum ComputerPrompt {
    static let text = """
    You can see and steer the user's computer. For anything about what is on screen, what they are looking at, or an \
    error message, call look_at_screens (a vision model reads real screenshots); look_at_window for one app. Use \
    screen_text (OCR) only as a quiet fallback. frontmost, browser_tabs, apps_running and finder_selection answer \
    "what am I in / what is open". For "bring up / switch to X" use app_focus, or window_focus for one window. \
    Look only when the question needs it. Never read out passwords, keys or tokens.
    """
}
