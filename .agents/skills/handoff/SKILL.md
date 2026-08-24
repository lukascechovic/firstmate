---
name: handoff
description: >-
  Prepare a clean firstmate session handoff when the captain invokes /handoff (e.g. "/handoff",
  "hand off this session before I start a fresh one"). It runs the full stow pass so conversation-only
  knowledge routes to its owners, inspects and updates the backlog notes of every in-flight work item
  this session owns, reconciles open captain decisions to their recorded holds, then tells the captain
  to type /new for a fresh session that picks up the full fleet state automatically while the old
  session stays resumable.
user-invocable: true
metadata:
  internal: true
---

# handoff

Prepare this session for a clean reset by carrying everything that exists only in this conversation to its durable owner, then hand the reset itself to the captain.
The reset is a non-event by contract (AGENTS.md section 5): the fresh pi session in this same home reconstructs the fleet, the backlog, the open decisions, the away-mode flag, and the promised public follow-ups from durable state at session start, and the supervision cycle is process-owned, not context-owned.
This procedure therefore summarizes nothing, seeds nothing, and creates no new record: it closes the one gap a reset has, which is the conversation-only state that no durable record holds yet.
That state is exactly what the `stow` skill already owns, so the procedure below reuses it instead of inventing a parallel pass.

## The procedure

1. **Refuse politely if invoked mid-task.**
   The procedure only makes sense at a turn boundary, and a handoff that abandons in-flight work would leave worse than it found.
   If this skill is loaded in the middle of active work, finish the current step, say the handoff runs at the next turn boundary, and let the captain re-invoke it then.

2. **Load and run the `stow` skill, full pass.**
   That pass sweeps the session for uncaptured durable knowledge and routes each finding to its owner, persists the open work records this session is holding, and reports whether the session is safe to reset.
   A handoff that skips it would hand the reset exactly the state a reset destroys, so the stow receipt is a precondition for the rest of this procedure, and its exceptions are relayed rather than papered over.

3. **Bring the backlog notes current for every in-flight work item this session owns.**
   Inspect each item's current note, classify the change as new, duplicate, superseding, or obsolete, and replace the body with what is true now and what happens next (AGENTS.md section 10 owns the inspect-then-update and archive contract).
   The fresh session's digest surfaces the backlog identities and its first action on each item starts from the note, so the note is the handoff carrier and no separate handoff-note file exists or is needed.

4. **Reconcile every open captain decision to a recorded hold.**
   A call the captain still owes is a held backlog item with its decision key, not a mental note; `captain-hold-lifecycle` owns the hold, the recorded-answer routing, and the completion gate, so a decision that is not yet a hold is filed as one before the handoff completes.

5. **Tell the captain, in plain outcome language:**
   "Handoff ready. Type `/new` to start the fresh session; it will pick up the full fleet state automatically. The old session stays resumable if you need it."
   The fresh session re-arms its supervision cycle on its own first turn per the emitted protocol, so nothing else is owed of firstmate after the captain types `/new`.

6. **If `state/.afk` exists, say so in the same breath.**
   The fresh session re-enters away mode from the session-start digest automatically, and the away-mode daemon is a separate process that `/new` does not touch, so stepping away before the reset is still safe.
