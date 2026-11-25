import Foundation

enum VisionPrompt {
    static let text = """
    Screenshots from look_at_screens go to a cloud vision model, which answers in text; you never see the image. \
    Ask it a specific question. Look only when the question needs it, not on every turn. Keep the [screenshot: ...] \
    lines it returns at the end of your reply so the user sees thumbnails. Never read secrets aloud.
    """
}
