import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  estimateTokens,
  getLastAssistantUsage,
  sessionEntryToContextMessages,
  type ExtensionAPI,
  type ExtensionContext,
} from "@earendil-works/pi-coding-agent";
import {
  classifyFirstmateCurrentOperationalText,
  encodeFirstmateOperationalInput,
} from "./lib/fm-operational-input.ts";

let guardFollowupActive = false;

type LockOwnership = "owned" | "missing" | "other";

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const marker = `${state}/.pi-turnend-extension-loaded`;
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;

function parentPid(pid: string): string {
  const result = spawnSync("ps", ["-o", "ppid=", "-p", pid], { encoding: "utf8" });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

function lockOwnership(): LockOwnership {
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return "missing";
  }
  if (!/^[0-9]+$/.test(lockPid) || lockPid === "1") return "other";
  let pid = String(process.pid);
  for (let i = 0; i < 8; i += 1) {
    if (pid === lockPid) return "owned";
    pid = parentPid(pid);
    if (!pid || pid === "1") break;
  }
  return pidAlive(lockPid) ? "other" : "missing";
}

function markLoaded(): void {
  if (!existsSync(state) || lockOwnership() === "other") return;
  writeFileSync(marker, `${extensionVersion}\n${process.pid}\n`);
}

// Pi's session_start reasons are startup | reload | new | resume | fork, and a
// separate session_compact event fires after a compaction. "new" is Pi's /clear
// while reload, resume, and fork all keep prior context.
const sessionstartDeliveryBytes = 512 * 1024;

type SessionStartContext = {
  sessionManager?: {
    getHeader?: () => { timestamp?: unknown } | null | undefined;
  };
};

function restoredSessionEvidence(ctx: SessionStartContext): boolean {
  try {
    const timestamp = ctx.sessionManager?.getHeader?.()?.timestamp;
    const createdAt = typeof timestamp === "string" ? Date.parse(timestamp) : Number.NaN;
    return Number.isFinite(createdAt) && createdAt < performance.timeOrigin;
  } catch {
    return false;
  }
}

function startupRebuildSource(ctx: SessionStartContext): "resume" | "fork" | undefined {
  const args = process.argv.slice(2);
  const restored = restoredSessionEvidence(ctx);
  for (const arg of args) {
    if (arg === "--fork" || arg.startsWith("--fork=")) return "fork";
    if (
      restored && (
        arg === "-c" || arg === "--continue" ||
        arg === "-r" || arg === "--resume" ||
        arg === "--session" || arg.startsWith("--session=") ||
        arg === "--session-id" || arg.startsWith("--session-id=")
      )
    ) return "resume";
  }
  return undefined;
}
const sessionstartTruncatedMarker =
  "\n\nPI SESSION-START DELIVERY TRUNCATED - the digest exceeded 512 KiB. " +
  "Treat omitted context as unread and inspect the named files directly before acting on it.";

function runSessionstartHook(source: string): Promise<string> {
  return new Promise((resolveResult) => {
    const child = spawn(`${root}/bin/fm-sessionstart-run.sh`, ["--source", source], {
      stdio: ["ignore", "pipe", "ignore"],
    });
    const chunks: Buffer[] = [];
    let retainedBytes = 0;
    let truncated = false;
    child.stdout.on("data", (chunk: Buffer) => {
      if (retainedBytes >= sessionstartDeliveryBytes) {
        truncated = true;
        return;
      }
      const remaining = sessionstartDeliveryBytes - retainedBytes;
      const retained = chunk.length <= remaining ? chunk : chunk.subarray(0, remaining);
      chunks.push(retained);
      retainedBytes += retained.length;
      if (retained.length !== chunk.length) truncated = true;
    });
    child.on("error", () => resolveResult(""));
    child.on("close", (code) => {
      if (code !== 0) {
        resolveResult("");
        return;
      }
      const raw = Buffer.concat(chunks).toString("utf8").trim();
      resolveResult(truncated ? `${raw}${sessionstartTruncatedMarker}` : raw);
    });
  });
}

async function injectSessionstart(pi: ExtensionAPI, source: string): Promise<void> {
  const raw = await runSessionstartHook(source);
  if (!raw) return;
  try {
    // Pi is the only adapter that injects a MESSAGE rather than hook stdout, so
    // whatever it injects must carry operational provenance or the Ahoy skill
    // would have to guess whether it was captain-authored. The wrapper already
    // returns an encoded nudge on a context-preserving open, so only an
    // unencoded digest needs the marker added here.
    const content = classifyFirstmateCurrentOperationalText(raw)
      ? raw
      : encodeFirstmateOperationalInput("session-start", raw);
    pi.sendMessage({
      customType: "firstmate-sessionstart-nudge",
      content,
      display: false,
      details: { kind: "session-start" },
    });
  } catch {
  }
}

function runGuard(): Promise<{ code: number; stderr: string }> {
  return new Promise((resolveResult) => {
    const child = spawn(`${root}/bin/fm-turnend-guard.sh`, {
      stdio: ["pipe", "ignore", "pipe"],
    });
    let stderr = "";
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolveResult({ code: 0, stderr: "" }));
    child.on("close", (code) => resolveResult({ code: code ?? 0, stderr }));
    child.stdin.end('{"stop_hook_active":false}');
  });
}

// PreToolUse seatbelts (bin/fm-arm-pretool-check.sh, docs/arm-pretool-check.md;
// bin/fm-cd-pretool-check.sh, docs/cd-guard.md). Both piggyback on this same
// extension file rather than separate ones so no extra Pi -e flag is needed at
// launch - the primary already loads this file for the turn-end guard, and
// pi.on("tool_call", ...) can block (verified 2026-07-09 against pi 0.80.5:
// returning {block: true} prevents the bash command from running). Each owner
// script owns its own decision and is inert outside the real primary checkout.
function runChecker(script: string, command: string): Promise<{ code: number; stderr: string }> {
  return new Promise((resolveResult) => {
    const child = spawn(`${root}/bin/${script}`, ["--command", command], {
      stdio: ["ignore", "ignore", "pipe"],
    });
    let stderr = "";
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolveResult({ code: 0, stderr: "" }));
    child.on("close", (code) => resolveResult({ code: code ?? 0, stderr }));
  });
}

function runPretoolCheck(command: string): Promise<{ code: number; stderr: string }> {
  return runChecker("fm-arm-pretool-check.sh", command);
}

function runCdCheck(command: string): Promise<{ code: number; stderr: string }> {
  return runChecker("fm-cd-pretool-check.sh", command);
}

// Re-arm pi's own threshold compaction for providers that report no stream
// usage (V4, data/handoff-design/report.md sections 3.3 and 6). On this
// home's llmserver deployment every assistant message carries all-zero usage
// (the provider sets compat.supportsUsageInStreaming: false, so pi never
// requests stream usage), and pi's threshold auto-compaction bails on that:
// its estimate finds no valid usage and refuses to act on the char/4 estimate
// alone. The context still grows and the TUI percent still climbs on the
// estimate, but nothing graceful acts on it until a hard overflow. This
// re-arms the same trigger here: at or above 90% of the context window -
// deliberately just under the hosted-provider threshold, the only graceful
// trigger available on such homes - it calls pi's own compaction engine: pi's
// summary, pi's compaction entry, pi's session_compact event. The
// session_compact handler above already re-emits the full digest, which is
// exactly what a compacted session just lost, so the session heals with no
// human in the loop.
//
// Real cost: the ctx.compact() call is one extra local-model summarization
// request that can take tens of seconds to minutes on this hardware, and it
// runs idle (not interactive), so a false-positive trigger has a real but
// bounded cost, not a correctness risk.
//
// Inert on homes where the provider DOES report usage: the arm gate is pi's
// own "no valid assistant usage in the compaction-aware active context"
// condition (getLastAssistantUsage mirrors pi's getAssistantUsage: aborted,
// error, and all-zero usages are not valid usage), which is the exact
// condition that kills pi's native threshold trigger. Any provider that
// reports real usage keeps the native trigger as the sole owner, so this
// fallback never double-compacts there.
const compactionRearmPercent = 90;
// After a compaction attempt the digest re-emit and the post-compaction turn
// settle again well within this window. Suppress re-arming until it passes so
// a pathological still-over-threshold post-compaction context cannot chain one
// summarization call after another (a legitimate refill of the context past
// 90% takes far longer on supervisory turn sizes).
const compactionRearmQuietMs = 5 * 60 * 1000;

let compactionInFlight = false;
let lastCompactionAt = 0;
let lastCompactionAttemptAt = 0;

function estimatedContextPercent(ctx: ExtensionContext): number | null {
  const contextWindow = ctx.model?.contextWindow ?? 0;
  if (contextWindow <= 0) return null;
  // pi's own estimator (the char/4 heuristic the TUI footer percent falls
  // back to when usage is absent), applied to the compaction-aware active
  // context: the latest compaction summary plus the kept and subsequent
  // messages. pi's own getContextUsage percent is null on a zero-usage
  // provider after any compaction until a valid post-compaction usage appears
  // (which never does there), so the estimate is the only percent that keeps
  // working across compactions.
  let tokens = 0;
  for (const entry of ctx.sessionManager.buildContextEntries()) {
    for (const message of sessionEntryToContextMessages(entry)) {
      tokens += estimateTokens(message);
    }
  }
  return (tokens / contextWindow) * 100;
}

function rearmCompaction(ctx: ExtensionContext): void {
  // Only the primary session of this home - the process whose ancestry owns
  // the home's session lock - may re-arm compaction. Crew and ad-hoc
  // sessions keep pi's native overflow behavior unchanged.
  if (lockOwnership() !== "owned") return;
  if (compactionInFlight) return;
  if (Date.now() - lastCompactionAt < compactionRearmQuietMs) return;
  if (Date.now() - lastCompactionAttemptAt < compactionRearmQuietMs) return;
  // The zero-usage arm gate: no valid assistant usage in the compaction-aware
  // active context (mirrors estimatedContextPercent's scope below), the same
  // condition under which pi's own threshold trigger refuses to act. Using
  // the full unfiltered branch here would let stale pre-compaction usage from
  // an earlier provider mask an ongoing zero-usage condition post-compaction.
  if (getLastAssistantUsage(ctx.sessionManager.buildContextEntries()) !== undefined) return;
  const percent = estimatedContextPercent(ctx);
  if (percent === null || percent < compactionRearmPercent) return;
  compactionInFlight = true;
  lastCompactionAttemptAt = Date.now();
  try {
    ctx.compact({
      onComplete: () => {
        compactionInFlight = false;
        lastCompactionAt = Date.now();
      },
      onError: () => {
        compactionInFlight = false;
      },
    });
  } catch {
    compactionInFlight = false;
  }
}

export default function (pi: ExtensionAPI) {
  pi.on?.("session_start", async (event, ctx) => {
    const reason = String((event as { reason?: unknown }).reason ?? "");
    const source = reason === "startup"
      ? startupRebuildSource(ctx) ?? "startup"
      : { new: "clear", resume: "resume", fork: "fork" }[reason];
    markLoaded();
    if (!source) return;
    await injectSessionstart(pi, source);
  });

  // Pi's compaction equivalent. The digest is what a compacted session has just
  // lost, so re-emitting it here is the point rather than a side effect.
  pi.on?.("session_compact", async () => {
    // A completed compaction (manual, threshold, overflow, or this file's own
    // zero-usage re-arm) clears the in-flight flag and starts the re-arm's
    // post-compaction quiet window.
    compactionInFlight = false;
    lastCompactionAt = Date.now();
    await injectSessionstart(pi, "compact");
  });

  pi.on("tool_call", async (event) => {
    if (event.type !== "tool_call" || event.toolName !== "bash") return {};
    const command = String((event.input as { command?: unknown })?.command ?? "");
    if (!command) return {};
    const cdResult = await runCdCheck(command);
    if (cdResult.code === 2) {
      return { block: true, reason: cdResult.stderr.trim() || "denied by the cd-guard PreToolUse seatbelt" };
    }
    const result = await runPretoolCheck(command);
    if (result.code !== 2) return {};
    return { block: true, reason: result.stderr.trim() || "denied by the watcher-arm PreToolUse seatbelt" };
  });

  pi.on("agent_settled", async (_event, ctx) => {
    if (guardFollowupActive) {
      guardFollowupActive = false;
    } else {
      const result = await runGuard();
      if (result.code === 2) {
        guardFollowupActive = true;
        try {
          const content = encodeFirstmateOperationalInput(
            "turn-end-guard",
            "TURN WOULD END BLIND - supervision is off. " +
              "The watcher cycle is missing, failed, or unhealthy. Follow the harness recovery instruction below before ending the turn.\n\n" +
              result.stderr,
          );
          await pi.sendUserMessage(content, { deliverAs: "followUp" });
        } catch {
          guardFollowupActive = false;
        }
      }
    }

    // After the guard's existing logic, in every settled state: re-arm pi's
    // own threshold compaction on zero-usage providers (see rearmCompaction).
    rearmCompaction(ctx);
  });

  markLoaded();
}
