#pragma once

namespace pet::audio {
// Every step is required. In particular, an output or drain failure must not
// be acknowledged as completion or permit the microphone handoff to proceed.
template <typename Drain, typename CloseOutput, typename ResumeGate, typename Acknowledge>
bool completeSpeechPlayback(Drain&& drain, CloseOutput&& close_output,
                            ResumeGate&& resume_gate, Acknowledge&& acknowledge)
{
    return drain() && close_output() && resume_gate() && acknowledge();
}
}  // namespace pet::audio
