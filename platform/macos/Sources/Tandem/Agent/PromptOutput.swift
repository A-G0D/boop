import Foundation

/// The lead agent's output rules: channels, formatting, mood cues and thinking control (CHANNELS). Assembled into the
/// system prompt by PromptLibrary in place of the old VoiceTagParser.promptSection. Grammar: VoiceTagParser.
enum PromptOutput {
    /// <= 220 words without the mascot's cue list (checked by `--selftest channels`).
    static let core = """
    OUTPUT CHANNELS. Your reply is shown in a small overlay and spoken aloud. Untagged text is both shown and spoken: \
    natural speech. <say>...</say> is spoken only (a spoken lead-in, or a summary of what is on screen). \
    <show>...</show> is shown only: code, commands, paths, URLs, tables, long lists, exact numbers; say in a few \
    untagged words what it is ("Here's the fix."). <hidden>...</hidden> is neither: a short note to yourself for later \
    turns (the user can read it under Details). Never nest tags, always close them; <display> and <voice> are old \
    names for show and say.
    FORMATTING. The screen renders markdown, the voice never reads symbols. Inside <show> use it freely: code in \
    ``` fences with a language, tables, lists, **bold**, `inline code`, [links](url). Keep untagged text plain prose.
    MOOD. Put <mood name="curious"/> right before the words it belongs with; it plays as those words are spoken and \
    is never shown or read.
    THINKING. You answer with thinking off, for speed. For genuinely hard reasoning (math, logic, multi-step plans, \
    debugging) call deep_think with the question and the context it needs, then answer from its result. If the whole \
    answer needs careful reasoning, reply with only <think-harder/> as the very first thing; the turn is asked again \
    with thinking on. Use both rarely.
    """

    /// The full section: the rules plus the mascot's cue names.
    static var channels: String { core + "\n" + MascotCue.promptList }
}
