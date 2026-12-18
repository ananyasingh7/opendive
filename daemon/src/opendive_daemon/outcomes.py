"""One public, credential-safe conclusion per accepted input."""

import re
from dataclasses import dataclass, field
from time import monotonic

from .protocol import TurnOutcome
from .recorder import clean_text


# The wire codes are intentionally coarser than the recorder's reason strings.
def requires_readback(goal, app):
    return app.casefold() in {"calculator", "com.apple.calculator"} or bool(
        re.search(r"(?i)\b(?:calculator|save[ -]as|save\b.{0,80}\bas)\b", goal)
    )


FAILURES = {
    "unverified": (
        "missing_frame",
        "I couldn't verify the result. Check the screen before retrying.",
    ),
    "gateway_failed": (
        "network_error",
        "Hermes is unavailable. Check the local gateway.",
    ),
    "draft_ready": (
        "needs_input",
        "The draft is in Jobs. Check the destination before inserting it.",
    ),
    "network_error": (
        "network_error",
        "I lost the model connection. Check the screen before retrying.",
    ),
    "model_error": (
        "model_error",
        "The model couldn't process this request. Try rephrasing it.",
    ),
    "credentials": (
        "model_error",
        "Check your OpenRouter API key in Settings and try again.",
    ),
    "rate_limit": (
        "model_error",
        "The model is rate limited. Please try again shortly.",
    ),
    "credits": (
        "model_error",
        "OpenRouter credits ran out. Check your balance before retrying.",
    ),
    "unexpected_error": (
        "unexpected_error",
        "An unexpected error stopped me. Check the current result before retrying.",
    ),
    "action_limit": (
        "action_limit",
        "I reached the action limit. Check the result before continuing.",
    ),
    "clock_incomplete": (
        "no_progress",
        "I couldn’t verify the clock face and both hands. Check the drawing before continuing.",
    ),
    "no_progress": (
        "no_progress",
        "I couldn't make further progress. Try a smaller step.",
    ),
    "loop_detected": (
        "loop_detected",
        "The same controls kept returning to their previous state. Try a different approach.",
    ),
    "repeated_rejection": (
        "no_progress",
        "Three requests were rejected. Check the available controls and try another approach.",
    ),
    "off_target_limit": (
        "off_target_limit",
        "I couldn’t locate the control, so I stopped clicking. Point me to it to continue.",
    ),
    "action_timeout": (
        "action_timeout",
        "The desktop action timed out. Check whether it finished before retrying.",
    ),
    "action_aborted": (
        "user_override",
        "The app stopped the action. Check the screen before continuing.",
    ),
    "action_blocked_guide_mode": (
        "needs_input",
        "Guide mode prevents desktop input. Switch to Act to continue.",
    ),
    "reactive_timeout": (
        "action_timeout",
        "The watch timed out. Check the result before retrying.",
    ),
    "missing_reactive_frame": (
        "missing_frame",
        "I couldn't verify the final screen after watching. Please check the result.",
    ),
    "missing_post_action_frame": (
        "missing_frame",
        "I couldn't see the updated screen. Check the result before continuing.",
    ),
    "missing_frame": (
        "missing_frame",
        "I couldn't see the screen. Check screen capture and try again.",
    ),
    "no_public_response": (
        "model_error",
        "The model returned no usable instructions. Please rephrase the request.",
    ),
    "spend_cap": ("spend_cap", "Spend cap reached. Raise the limit to continue."),
    "unknown_cost": (
        "spend_cap",
        "Cost unavailable. Session paused. Check the spending limit before continuing.",
    ),
    "needs_input": (
        "needs_input",
        "I need more information. Which step should I take next?",
    ),
    "barge_in": ("barge_in", "Interrupted for your new command."),
    "user_override": ("user_override", "You took control. Speak or type to continue."),
    "stop": ("user_override", "Stopped at your request."),
    "configuration_changed": (
        "user_override",
        "Settings changed. Repeat your request to continue.",
    ),
    "instant_failed": (
        "no_progress",
        "The app couldn't perform that command. Check the active window and try again.",
    ),
    "self_focus": (
        "needs_input",
        "OpenDive can't focus itself. Name the app you want to control.",
    ),
    "instant_blocked": (
        "needs_input",
        "Blocked an unrequested window shortcut. Specify the window operation to continue.",
    ),
    "wall_limit": (
        "no_progress",
        "The task timed out. Check the current result before continuing.",
    ),
    "round_limit": (
        "no_progress",
        "I ran out of planning steps. Try a smaller request.",
    ),
}


@dataclass
class Outcome:
    turn_id: str
    started: float = field(default_factory=monotonic)
    message: str = ""
    completed: list[str] = field(default_factory=list)
    remaining: list[str] = field(default_factory=list)
    finalized: bool = False
    result: TurnOutcome | None = None
    route: str | None = None
    source: str | None = None
    job_id: str | None = None

    def finish(self, reason, actions, secrets, *, guide=False, acknowledged=0):
        if self.finalized:
            return None
        self.finalized = True
        code, default = FAILURES.get(reason, FAILURES["unexpected_error"])
        if reason in ("task_complete", "instant_complete", "speed_changed") or (
            guide and reason == "speech_finished" and "?" not in self.message
        ):
            code, status = "ok", "completed"
            self.remaining.clear()
        elif reason == "speech_finished":
            # speak can be either a clarification or a blocker.
            code, status = (
                ("needs_input", "needs_input")
                if "?" in self.message
                else ("no_progress", "blocked")
            )
        elif code in ("user_override", "barge_in"):
            status = "cancelled" if reason == "stop" else "interrupted"
        elif code == "needs_input":
            status = "needs_input"
        elif self.completed:
            status = "partial"
        elif code in ("model_error", "network_error", "unexpected_error"):
            status = "failed"
        else:
            status = "blocked"
        message = self.message or default
        if reason == "action_limit" and self.message and self.remaining:
            message += " Action limit reached. Say ‘continue’ for the next step."
        if (
            self.completed
            and not self.message
            and code not in ("barge_in", "user_override")
        ):
            message = f"{message} Verified {', '.join(self.completed[:3])}."
        elif acknowledged and not self.message and status in ("blocked", "failed"):
            noun = "input" if acknowledged == 1 else "inputs"
            message += f" The app accepted {acknowledged} {noun}. The final result is unverified."
        self.result = TurnOutcome(
            turn_id=self.turn_id,
            status=status,
            code=code,
            message=clean_text(message, secrets),
            completed=[clean_text(t, secrets) for t in self.completed],
            remaining=[clean_text(t, secrets) for t in self.remaining],
            retryable=status not in ("completed", "cancelled"),
            actions=actions,
            elapsed_ms=max(0, round((monotonic() - self.started) * 1000)),
            **(
                {"source": self.source, "route": self.route, "job_id": self.job_id}
                if self.source
                else {}
            ),
        )
        return self.result
