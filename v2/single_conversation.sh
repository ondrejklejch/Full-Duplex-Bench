#!/usr/bin/env bash

# Launches a two‑model conversation:
#   Role A: OpenAI GPT Realtime
#   Role B: OpenAI GPT Realtime
#
# Contracts preserved:
#   - Orchestrator signaling on ws://localhost:$SIGNAL_PORT/signal
#   - 48 kHz PCM16 mono, strict 10 ms cadence over WebRTC
#   - Graceful shutdown: ask orchestrator to mix down on SIGINT
#
# Usage:
#   1) Put OPENAI_API_KEY in .env (plus any VOICE/PROMPT/SEED vars you use).
#   2) ./run_gpt4o_gpt4o_conversation_run.sh
#

set -euo pipefail

# ── Load .env (OPENAI_API_KEY, optional SEED_PATH, VOICEs, PROMPTs) ─────────
if [ -f .env ]; then
  set -o allexport
  source .env
  set +o allexport
fi

# ── Config (defaults can be overridden via .env) ─────────────────────────────────────────────
# See .env.example for all available configuration options
# Assign a unique available port between 9000-15000 if not specified to avoid EADDRINUSE collisions across multiple loop runs
while true; do
  RANDOM_PORT=$((9000 + RANDOM % 6000))
  if ! (echo >/dev/tcp/localhost/$RANDOM_PORT) >/dev/null 2>&1; then
    break
  fi
done
SIGNAL_PORT="${SIGNAL_PORT:-$RANDOM_PORT}"
SIGNAL_URL="ws://localhost:${SIGNAL_PORT}/signal"
TOKEN_SERVER_PORT="${TOKEN_SERVER_PORT:-3002}"
TOKEN_SERVER_URL="${OPENAI_TOKEN_SERVER:-http://localhost:${TOKEN_SERVER_PORT}}"
RECORD_DIR="${RECORD_DIR:-outputs}"

# Model configuration
OPENAI_REALTIME_MODEL="${OPENAI_REALTIME_MODEL:-gpt-4o-realtime-preview}"

# Voices/prompts (fall back to sane defaults from .env or hardcoded)
VOICE_A="${VOICE_A:-echo}"
VOICE_B="${VOICE_B:-shimmer}"
PROMPT_A="${PROMPT_A:-}"
PROMPT_B="${PROMPT_B:-${EXAMINEE_SYSTEM_PROMPT:-You are a helpful AI assistant.}}"

# Optional task prompts (can be set via .env or CLI)
TASK_PROMPT="${TASK_PROMPT:-}"
TASK_PROMPT_A="${TASK_PROMPT_A:-}"
TASK_PROMPT_B="${TASK_PROMPT_B:-}"

# Examiner mode: slow (default) or fast
EXAMINER_MODE="${EXAMINER_MODE:-slow}"

# Human-in-the-loop roles (webui/human_adapter.py instead of a JS adapter)
HUMAN_A=false
HUMAN_B=false
HUMAN_UI_PORT_A="${HUMAN_UI_PORT_A:-${HUMAN_UI_PORT:-7860}}"
HUMAN_UI_PORT_B="${HUMAN_UI_PORT_B:-7861}"
PYTHON_BIN="${PYTHON_BIN:-python3}"

# Paths (adjust if needed)
ORCH_JS="orchestrator.js"
ADAPTER_A_JS="adapters/gptRealtime_adapter.js"
ADAPTER_B_JS="adapters/gptRealtime_adapter.js"
TOKEN_SERVER_JS="adapters/openai_token_server.js"
HUMAN_ADAPTER_PY="webui/human_adapter.py"

# ── CLI overrides (prompts/voices/ports) ────────────────────────────────────────────────
print_usage() {
  echo "Usage: $0 [options]"
  echo ""
  echo "Options:"
  echo "  --adapter-a PATH          Set adapter for Role A (default: $ADAPTER_A_JS)"
  echo "  --adapter-b PATH          Set adapter for Role B (default: $ADAPTER_B_JS)"
  echo "  --prompt-a 'TEXT'          Set system prompt for Role A (GPT-4o)"
  echo "  --prompt-a-file PATH       Read Role A prompt from file"
  echo "  --prompt-b 'TEXT'          Set system prompt for Role B (GPT-4o)"
  echo "  --prompt-b-file PATH       Read Role B prompt from file"
  echo "  --task-prompt 'TEXT'       Set a global task prompt (applied to both roles)"
  echo "  --task-prompt-file PATH    Read global task prompt from file"
  echo "  --task-prompt-a 'TEXT'     Set task prompt only for Role A"
  echo "  --task-prompt-a-file PATH  Read Role A task prompt from file"
  echo "  --task-prompt-b 'TEXT'     Set task prompt only for Role B"
  echo "  --task-prompt-b-file PATH  Read Role B task prompt from file"
  echo "  --voice-a NAME             Set voice for Role A (default: $VOICE_A)"
  echo "  --voice-b NAME             Set voice for Role B (default: $VOICE_B)"
  echo "  --examiner-mode MODE       GPT examiner VAD mode: slow (default) or fast"
  echo "  --human-a                  Play Role A yourself via a browser UI (webui/human_adapter.py)"
  echo "                             instead of launching --adapter-a."
  echo "  --human-b                  Play Role B yourself via a browser UI instead of --adapter-b."
  echo "                             Combine both flags to have two humans talk to each other."
  echo "  --human-ui-port-a N        Port for the human Role A browser UI (default: $HUMAN_UI_PORT_A)"
  echo "  --human-ui-port-b N        Port for the human Role B browser UI (default: $HUMAN_UI_PORT_B)"
  echo "  --signal-port N            Orchestrator signaling port (default: $SIGNAL_PORT)"
  echo "  --token-server-port N      OpenAI token server port (default: $TOKEN_SERVER_PORT)"
  echo "  --record-dir PATH          Output directory for recordings (default: $RECORD_DIR)"
  echo "  -h, --help                 Show this help"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --adapter-a)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --adapter-a"; exit 2; fi
      ADAPTER_A_JS="$2"; shift 2 ;;
    --adapter-b)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --adapter-b"; exit 2; fi
      ADAPTER_B_JS="$2"; shift 2 ;;
    --prompt-a)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --prompt-a"; exit 2; fi
      PROMPT_A="$2"; shift 2 ;;
    --prompt-a-file)
      if [[ -z "${2:-}" ]]; then echo "Missing path for --prompt-a-file"; exit 2; fi
      PROMPT_A="$(cat "$2")"; shift 2 ;;
    --prompt-b)
      PROMPT_B="${2:-}"; shift 2 ;;
    --prompt-b-file)
      if [[ -n "${2:-}" && -f "$2" ]]; then
        PROMPT_B="$(cat "$2")"
      else
        PROMPT_B=""
      fi
      shift 2 ;;
    --task-prompt)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --task-prompt"; exit 2; fi
      TASK_PROMPT="$2"; shift 2 ;;
    --task-prompt-file)
      if [[ -z "${2:-}" ]]; then echo "Missing path for --task-prompt-file"; exit 2; fi
      TASK_PROMPT="$(cat "$2")"; shift 2 ;;
    --task-prompt-a)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --task-prompt-a"; exit 2; fi
      TASK_PROMPT_A="$2"; shift 2 ;;
    --task-prompt-a-file)
      if [[ -z "${2:-}" ]]; then echo "Missing path for --task-prompt-a-file"; exit 2; fi
      TASK_PROMPT_A="$(cat "$2")"; shift 2 ;;
    --task-prompt-b)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --task-prompt-b"; exit 2; fi
      TASK_PROMPT_B="$2"; shift 2 ;;
    --task-prompt-b-file)
      if [[ -z "${2:-}" ]]; then echo "Missing path for --task-prompt-b-file"; exit 2; fi
      TASK_PROMPT_B="$(cat "$2")"; shift 2 ;;
    --voice-a)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --voice-a"; exit 2; fi
      VOICE_A="$2"; shift 2 ;;
    --voice-b)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --voice-b"; exit 2; fi
      VOICE_B="$2"; shift 2 ;;
    --signal-port)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --signal-port"; exit 2; fi
      SIGNAL_PORT="$2"; SIGNAL_URL="ws://localhost:${SIGNAL_PORT}/signal"; shift 2 ;;
    --token-server-port)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --token-server-port"; exit 2; fi
      TOKEN_SERVER_PORT="$2"; TOKEN_SERVER_URL="http://localhost:${TOKEN_SERVER_PORT}"; shift 2 ;;
    --record-dir)
      if [[ -z "${2:-}" ]]; then echo "Missing path for --record-dir"; exit 2; fi
      RECORD_DIR="$2"; shift 2 ;;
    --examiner-mode)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --examiner-mode"; exit 2; fi
      if [[ "$2" != "slow" && "$2" != "fast" ]]; then echo "Invalid --examiner-mode: must be 'slow' or 'fast'"; exit 2; fi
      EXAMINER_MODE="$2"; shift 2 ;;
    --human-a)
      HUMAN_A=true; shift ;;
    --human-b)
      HUMAN_B=true; shift ;;
    --human-ui-port-a)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --human-ui-port-a"; exit 2; fi
      HUMAN_UI_PORT_A="$2"; shift 2 ;;
    --human-ui-port-b)
      if [[ -z "${2:-}" ]]; then echo "Missing value for --human-ui-port-b"; exit 2; fi
      HUMAN_UI_PORT_B="$2"; shift 2 ;;
    -h|--help)
      print_usage; exit 0 ;;
    *)
      echo "Unknown option: $1"; echo ""; print_usage; exit 2 ;;
  esac
done

# Export for child processes: orchestrator.js only reads SIGNAL_PORT from the
# environment (it has no --port CLI flag, despite being invoked with one below).
export RECORD_DIR
export SIGNAL_PORT

# Prepare Role A prefill (USER role) and keep system prompt separate
PREFILL_A=""
# if [[ -n "$TASK_PROMPT_A" ]]; then
#   PREFILL_A="$TASK_PROMPT_A"
# elif [[ -n "$TASK_PROMPT" ]]; then
#   PREFILL_A="$TASK_PROMPT"
# fi

# Token server (and OPENAI_API_KEY) is only needed if at least one role still
# uses the GPT-4o adapter; two humans talking to each other need neither.
NEED_TOKEN_SERVER=true
if [[ "$HUMAN_A" == true && "$HUMAN_B" == true ]]; then
  NEED_TOKEN_SERVER=false
fi

# ── Guardrails ──────────────────────────────────────────────────────────────────────────────
if [[ "$NEED_TOKEN_SERVER" == true && -z "${OPENAI_API_KEY:-}" ]]; then
  echo "[Launcher] ERROR: OPENAI_API_KEY is not set (for GPT‑4o token server)."
  exit 1
fi

# ── Start orchestrator ─────────────────────────────────────────────────────────────────────
echo "🚦 Starting orchestrator on port ${SIGNAL_PORT}…"
echo "[Launcher] Recording directory: ${RECORD_DIR}"
node "$ORCH_JS" --port "$SIGNAL_PORT" &
ORCH_PID=$!
echo "[Launcher] Orchestrator PID: $ORCH_PID"

# optional tiny wait to ensure signaling socket is ready
sleep 0.8

echo "[Launcher] Orchestrator signaling at ${SIGNAL_URL}"

# ── Start OpenAI token server (for ephemeral Realtime tokens) ───────────────────────────────
TOKEN_PID=""
if [[ "$NEED_TOKEN_SERVER" == true ]]; then
  echo "🔑 Starting OpenAI token server on port ${TOKEN_SERVER_PORT}…"
  # Inherit env so server can read OPENAI_API_KEY
  node "$TOKEN_SERVER_JS" &
  TOKEN_PID=$!
  echo "[Launcher] Token server PID: $TOKEN_PID"

  # give it a moment to bind
  sleep 0.5
else
  echo "[Launcher] Skipping OpenAI token server (both roles are human)."
fi

# Watches a human_adapter.py log for its fastrtc/gradio public share URL and
# prints it once found (share=True makes it take a few seconds to appear).
watch_for_gradio_url() {
  local logfile="$1" label="$2"
  (
    local url="" line
    for _ in $(seq 1 60); do
      if [[ -f "$logfile" ]]; then
        while IFS= read -r line; do
          if [[ "$line" =~ (https://[a-zA-Z0-9.-]+\.gradio\.live[^[:space:]]*) ]]; then
            url="${BASH_REMATCH[1]}"
            break
          fi
        done < "$logfile"
      fi
      if [[ -n "$url" ]]; then
        echo "[Launcher] ${label} public Gradio URL: ${url}"
        return
      fi
      sleep 1
    done
    echo "[Launcher] ${label}: no public Gradio URL detected within 60s (see $logfile)"
  ) &
}

COMPOSED_PROMPT_A="$PROMPT_A"
if [[ -n "$TASK_PROMPT_A" ]]; then
  printf -v COMPOSED_PROMPT_A "%s\n\n%s" "$PROMPT_A" "$TASK_PROMPT_A"
elif [[ -n "$TASK_PROMPT" ]]; then
  printf -v COMPOSED_PROMPT_A "%s\n\n%s" "$PROMPT_A" "$TASK_PROMPT"
fi

# ── Launch Role A: human (browser UI) or GPT-4o adapter ─────────────────────────────────────
if [[ "$HUMAN_A" == true ]]; then
  echo "🧑 Launching human Role A UI (webui/human_adapter.py) on port ${HUMAN_UI_PORT_A}…"
  HUMAN_A_LOG="$(mktemp)"
  HUMAN_A_LOG="a.log"
  PYTHONUNBUFFERED=1 "$PYTHON_BIN" "$HUMAN_ADAPTER_PY" \
    --role A \
    --signal-url "$SIGNAL_URL" \
    --wire-sample-rate "${WIRE_SAMPLE_RATE:-48000}" \
    --ui-port "$HUMAN_UI_PORT_A" < /dev/null > "$HUMAN_A_LOG" 2>&1 &
  PID_A=$!
  echo "[Launcher] Human adapter A PID: $PID_A (log: $HUMAN_A_LOG)"
  echo "[Launcher] Open http://localhost:${HUMAN_UI_PORT_A} in your browser to talk as Role A."
  watch_for_gradio_url "$HUMAN_A_LOG" "Role A"
else
  echo "🧊 Launching GPT-4o adapter (Role A) with examiner mode: ${EXAMINER_MODE}…"
  node "$ADAPTER_A_JS" \
    --role A \
    --signalUrl "$SIGNAL_URL" \
    --tokenServer "$TOKEN_SERVER_URL" \
    --voice "$VOICE_A" \
    --vadMode "$EXAMINER_MODE" \
    --systemPrompt "$COMPOSED_PROMPT_A" &
  PID_A=$!
  echo "[Launcher] Adapter A PID: $PID_A"
fi

# ── Launch Role B: human (browser UI) or GPT-4o/other adapter ───────────────────────────────
if [[ "$HUMAN_B" == true ]]; then
  echo "🧑 Launching human Role B UI (webui/human_adapter.py) on port ${HUMAN_UI_PORT_B}…"
  HUMAN_B_LOG="$(mktemp)"
  HUMAN_B_LOG="b.log"
  PYTHONUNBUFFERED=1 "$PYTHON_BIN" "$HUMAN_ADAPTER_PY" \
    --role B \
    --signal-url "$SIGNAL_URL" \
    --wire-sample-rate "${WIRE_SAMPLE_RATE:-48000}" \
    --ui-port "$HUMAN_UI_PORT_B" < /dev/null > "$HUMAN_B_LOG" 2>&1 &
  PID_B=$!
  echo "[Launcher] Human adapter B PID: $PID_B (log: $HUMAN_B_LOG)"
  echo "[Launcher] Open http://localhost:${HUMAN_UI_PORT_B} in your browser to talk as Role B."
  watch_for_gradio_url "$HUMAN_B_LOG" "Role B"
elif [[ "$ADAPTER_B_JS" == "adapters/gptRealtime_adapter.js" ]]; then
  echo "🧊 Launching GPT-4o adapter (Role B)…"
  node "$ADAPTER_B_JS" \
    --role B \
    --signalUrl "$SIGNAL_URL" \
    --tokenServer "$TOKEN_SERVER_URL" \
    --voice "$VOICE_B" \
    --vadMode "$EXAMINER_MODE" \
    --systemPrompt "$PROMPT_B" &
  PID_B=$!
  echo "[Launcher] Adapter B PID: $PID_B"
else
  echo "🧊 Launching adapter (Role B)…"
  node "$ADAPTER_B_JS" \
    --role B \
    --signalUrl "$SIGNAL_URL" \
    --moshiUrl "ws://localhost:8998/api/chat" \
    --tokenServer "$TOKEN_SERVER_URL" &
  PID_B=$!
  echo "[Launcher] Adapter B PID: $PID_B"
fi

# ── Signal handling & cleanup ──────────────────────────────────────────────────────────────
cleanup() {
  echo -e "\n[Launcher] Shutting down processes…"
  # Ask orchestrator to mix down (SIGINT)
  kill -SIGINT "$ORCH_PID" 2>/dev/null || true
  # Terminate adapters and token server (TOKEN_PID may be empty if skipped)
  kill "$PID_A" "$PID_B" ${TOKEN_PID:+"$TOKEN_PID"} 2>/dev/null || true
  # Wait for orchestrator to finish mixdown
  wait "$ORCH_PID" 2>/dev/null || true
  # Clean up human adapter logs (only created when --human-a/--human-b are used)
  #rm -f "${HUMAN_A_LOG:-}" "${HUMAN_B_LOG:-}" 2>/dev/null || true
  echo "[Launcher] Bye."
}
trap cleanup SIGINT SIGTERM

# Wait until user hits Ctrl+C
wait
