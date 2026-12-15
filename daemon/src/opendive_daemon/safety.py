"""Runtime desktop policy. Act dispatches directly, Guide never dispatches."""

from .protocol import State


def desktop_block(mode, state):
    """Recheck the live mode and lifecycle even for stale model tool calls."""
    if mode != "act":
        return "blocked_guide_mode"
    if state not in (State.LISTENING, State.THINKING, State.ACTING):
        return "session_inactive"
    return None
