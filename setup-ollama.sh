#!/usr/bin/env bash
# =============================================================================
# setup-ollama.sh — Automated Ollama LLM API Server Setup for Ubuntu
# Tested on: Ubuntu 20.04 / 22.04 / 24.04 (Server & Desktop)
# Usage:
#   chmod +x setup-ollama.sh
#   sudo ./setup-ollama.sh
#   sudo ./setup-ollama.sh --model qwen2.5:7b   # specify model
#   sudo ./setup-ollama.sh --model qwen2.5:3b --port 11434
# =============================================================================

set -euo pipefail

# ─── Defaults ────────────────────────────────────────────────────────────────
DEFAULT_MODEL="qwen2.5:7b"
OLLAMA_PORT=11434
OLLAMA_HOST="0.0.0.0"   # Listen on all interfaces (makes it a server)
LOG_FILE="/var/log/ollama-setup.log"
OLLAMA_SERVICE="/etc/systemd/system/ollama.service"

# ─── Colors ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ─── Argument Parsing ─────────────────────────────────────────────────────────
MODEL="$DEFAULT_MODEL"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --model) MODEL="$2"; shift 2 ;;
    --port)  OLLAMA_PORT="$2"; shift 2 ;;
    --help)
      echo "Usage: sudo $0 [--model MODEL_NAME] [--port PORT]"
      echo "  --model   Ollama model to pull (default: $DEFAULT_MODEL)"
      echo "  --port    Port to expose API on (default: $OLLAMA_PORT)"
      echo ""
      echo "Recommended models for 8GB RAM:"
      echo "  qwen2.5:3b   ~2GB  Fast & capable"
      echo "  qwen2.5:7b   ~5GB  Best quality (default)"
      echo "  llama3.2:3b  ~2GB  General purpose"
      echo "  phi3.5       ~2GB  Microsoft model"
      echo "  gemma2:2b    ~1.6GB Lightest option"
      exit 0 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

# ─── Logging ─────────────────────────────────────────────────────────────────
exec > >(tee -a "$LOG_FILE") 2>&1

log()     { echo -e "${GREEN}[✓]${NC} $1"; }
info()    { echo -e "${CYAN}[i]${NC} $1"; }
warn()    { echo -e "${YELLOW}[!]${NC} $1"; }
error()   { echo -e "${RED}[✗]${NC} $1"; exit 1; }
section() { echo -e "\n${BOLD}${CYAN}══ $1 ══${NC}"; }

# ─── Root Check ──────────────────────────────────────────────────────────────
if [[ "$EUID" -ne 0 ]]; then
  error "Please run as root: sudo $0"
fi

# ─── System Info ─────────────────────────────────────────────────────────────
section "System Information"
TOTAL_RAM_MB=$(free -m | awk '/^Mem:/ {print $2}')
TOTAL_RAM_GB=$(awk "BEGIN {printf \"%.1f\", $TOTAL_RAM_MB/1024}")
CPU_CORES=$(nproc)
DISK_FREE_GB=$(df -BG / | awk 'NR==2 {gsub("G",""); print $4}')
UBUNTU_VERSION=$(lsb_release -rs 2>/dev/null || echo "unknown")

info "Ubuntu Version : $UBUNTU_VERSION"
info "RAM            : ${TOTAL_RAM_GB}GB total"
info "CPU Cores      : $CPU_CORES"
info "Free Disk      : ${DISK_FREE_GB}GB"
info "Selected Model : $MODEL"
info "API Port       : $OLLAMA_PORT"

# ─── RAM Warning ─────────────────────────────────────────────────────────────
if (( TOTAL_RAM_MB < 6000 )) && [[ "$MODEL" == "qwen2.5:7b" ]]; then
  warn "Less than 6GB RAM detected. Switching to qwen2.5:3b for stability."
  MODEL="qwen2.5:3b"
fi

# ─── Disk Space Check ────────────────────────────────────────────────────────
if (( DISK_FREE_GB < 10 )); then
  error "Not enough free disk space. Need at least 10GB, have ${DISK_FREE_GB}GB."
fi

# ─── Detect GPU ──────────────────────────────────────────────────────────────
section "GPU Detection"
HAS_NVIDIA=false
if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null; then
  HAS_NVIDIA=true
  GPU_INFO=$(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader 2>/dev/null || echo "NVIDIA GPU")
  log "NVIDIA GPU detected: $GPU_INFO"
else
  info "No NVIDIA GPU detected — running in CPU mode"
  info "For GPU support, install NVIDIA drivers first, then re-run this script"
fi

# ─── Update System ───────────────────────────────────────────────────────────
section "System Update"
info "Updating package lists..."
apt-get update -qq
log "Package lists updated"

# Install dependencies
info "Installing dependencies..."
apt-get install -y -qq curl wget ca-certificates gnupg lsb-release \
  net-tools ufw systemd 2>/dev/null
log "Dependencies installed"

# ─── Install Ollama ──────────────────────────────────────────────────────────
section "Installing Ollama"

if command -v ollama &>/dev/null; then
  CURRENT_VERSION=$(ollama --version 2>/dev/null | grep -oP '\d+\.\d+\.\d+' || echo "unknown")
  info "Ollama already installed (version: $CURRENT_VERSION), upgrading..."
fi

info "Downloading and installing Ollama..."
curl -fsSL https://ollama.com/install.sh | sh
log "Ollama installed successfully"

OLLAMA_VERSION=$(ollama --version 2>/dev/null | grep -oP '\d+\.\d+\.\d+' || echo "unknown")
log "Ollama version: $OLLAMA_VERSION"

# ─── Configure Ollama as a Server ────────────────────────────────────────────
section "Configuring Ollama as a Server"

# Create dedicated user if doesn't exist
if ! id "ollama" &>/dev/null; then
  useradd -r -s /bin/false -m -d /usr/share/ollama ollama
  log "Created ollama system user"
fi

# Create model storage directory (use /var/lib/ollama — always writable)
OLLAMA_MODELS_DIR="/var/lib/ollama/.ollama/models"
mkdir -p "$OLLAMA_MODELS_DIR"
chown -R ollama:ollama /var/lib/ollama
log "Model storage directory: $OLLAMA_MODELS_DIR"

# ─── Write Systemd Service ───────────────────────────────────────────────────
info "Writing systemd service..."
cat > "$OLLAMA_SERVICE" <<EOF
[Unit]
Description=Ollama Local LLM API Server
Documentation=https://ollama.com
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ollama
Group=ollama
ExecStart=/usr/local/bin/ollama serve
Restart=always
RestartSec=3
Environment="OLLAMA_HOST=${OLLAMA_HOST}:${OLLAMA_PORT}"
Environment="OLLAMA_MODELS=${OLLAMA_MODELS_DIR}"
Environment="OLLAMA_NUM_PARALLEL=2"
Environment="OLLAMA_MAX_LOADED_MODELS=1"

# Logging
StandardOutput=journal
StandardError=journal
SyslogIdentifier=ollama

# Hardening
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
EOF

log "Systemd service written to $OLLAMA_SERVICE"

# ─── Enable and Start Service ────────────────────────────────────────────────
section "Starting Ollama Service"
systemctl daemon-reload
systemctl enable ollama
systemctl restart ollama

# Wait for service to be ready
info "Waiting for Ollama API to be ready..."
MAX_WAIT=30
WAITED=0
until curl -sf "http://localhost:${OLLAMA_PORT}/" &>/dev/null; do
  sleep 1
  WAITED=$((WAITED + 1))
  if (( WAITED >= MAX_WAIT )); then
    error "Ollama API did not start within ${MAX_WAIT}s. Check: journalctl -u ollama -n 50"
  fi
done
log "Ollama API is live on port $OLLAMA_PORT"

# ─── Pull the Model ──────────────────────────────────────────────────────────
section "Pulling Model: $MODEL"
info "This may take a few minutes depending on your internet speed..."

# Run pull as ollama user
OLLAMA_HOST="http://localhost:${OLLAMA_PORT}" sudo -u ollama \
  OLLAMA_MODELS="$OLLAMA_MODELS_DIR" \
  /usr/local/bin/ollama pull "$MODEL" \
  || error "Failed to pull model '$MODEL'. Check internet connection or try a different model."

log "Model '$MODEL' downloaded successfully"

# ─── Configure Firewall ──────────────────────────────────────────────────────
section "Firewall Configuration"
if command -v ufw &>/dev/null; then
  UFW_STATUS=$(ufw status | grep -i "Status:" | awk '{print $2}')
  if [[ "$UFW_STATUS" == "active" ]]; then
    ufw allow "${OLLAMA_PORT}/tcp" comment "Ollama LLM API" &>/dev/null
    log "UFW rule added: port $OLLAMA_PORT open"
  else
    info "UFW is inactive — skipping firewall rule"
    info "To enable later: ufw allow ${OLLAMA_PORT}/tcp && ufw enable"
  fi
else
  warn "UFW not found. Make sure port $OLLAMA_PORT is open in your VM's security group."
fi

# ─── Quick Smoke Test ────────────────────────────────────────────────────────
section "Smoke Test"
info "Running a quick inference test..."

TEST_RESPONSE=$(curl -sf http://localhost:${OLLAMA_PORT}/api/generate \
  -d "{\"model\": \"${MODEL}\", \"prompt\": \"Reply with only: OK\", \"stream\": false}" \
  | grep -o '"response":"[^"]*"' | head -1 || echo "test_failed")

if echo "$TEST_RESPONSE" | grep -qi "ok\|response"; then
  log "Inference test passed!"
else
  warn "Inference test inconclusive (model may still be loading). Test manually below."
fi

# ─── Get Server IP ───────────────────────────────────────────────────────────
SERVER_IP=$(hostname -I | awk '{print $1}')

# ─── Final Summary ───────────────────────────────────────────────────────────
section "Setup Complete"
echo ""
echo -e "${BOLD}${GREEN}✅ Ollama is running as a local LLM API server!${NC}"
echo ""
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "  ${BOLD}API Base URL  :${NC} http://${SERVER_IP}:${OLLAMA_PORT}"
echo -e "  ${BOLD}Active Model  :${NC} $MODEL"
echo -e "  ${BOLD}Service       :${NC} systemctl status ollama"
echo -e "  ${BOLD}Logs          :${NC} journalctl -u ollama -f"
echo -e "  ${BOLD}Setup Log     :${NC} $LOG_FILE"
echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
echo -e "${BOLD}Quick API Tests:${NC}"
echo ""
echo -e "  ${CYAN}# List loaded models${NC}"
echo -e "  curl http://${SERVER_IP}:${OLLAMA_PORT}/api/tags"
echo ""
echo -e "  ${CYAN}# Chat completion (streaming)${NC}"
echo -e "  curl http://${SERVER_IP}:${OLLAMA_PORT}/api/generate \\"
echo -e "    -d '{\"model\": \"${MODEL}\", \"prompt\": \"Hello!\"}'"
echo ""
echo -e "  ${CYAN}# OpenAI-compatible endpoint${NC}"
echo -e "  curl http://${SERVER_IP}:${OLLAMA_PORT}/v1/chat/completions \\"
echo -e "    -H 'Content-Type: application/json' \\"
echo -e "    -d '{\"model\": \"${MODEL}\", \"messages\": [{\"role\": \"user\", \"content\": \"Hello\"}]}'"
echo ""
echo -e "  ${CYAN}# Pull more models${NC}"
echo -e "  ollama pull llama3.2:3b"
echo -e "  ollama pull phi3.5"
echo -e "  ollama pull gemma2:2b"
echo ""
echo -e "${BOLD}Service Management:${NC}"
echo -e "  sudo systemctl restart ollama"
echo -e "  sudo systemctl stop ollama"
echo -e "  sudo systemctl status ollama"
echo ""