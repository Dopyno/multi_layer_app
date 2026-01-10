#!/usr/bin/env bash

#############################################
# Multi-layer Application Deployment Script
# Simple deployment without PM2
#############################################

set -euo pipefail

# ============== CONFIGURATION ==============
APP_USER="devop"
REPO_URL="git@github.com:Dopyno/multi_layer_app.git"
REPO_DIR="/opt/multi_layer_app/multi_layer_application/multi_layer_app"
APP_DIR="${REPO_DIR}"
BRANCH="main"

# Database Configuration
DB_NAME="mydb"
DB_USER="myapp_user"
DB_PASS="myapp_password"

# Logging
LOG_FILE="/var/log/multiapp_deploy.log"
PID_DIR="/tmp/multiapp"
BACKEND_PID="${PID_DIR}/backend.pid"
FRONTEND_PID="${PID_DIR}/frontend.pid"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# ============== LOGGING ==============
log() {
    echo -e "${BLUE}[INFO]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $*" | tee -a "$LOG_FILE"
}

success() {
    echo -e "${GREEN}[SUCCESS]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $*" | tee -a "$LOG_FILE"
}

warn() {
    echo -e "${YELLOW}[WARNING]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $*" | tee -a "$LOG_FILE"
}

error() {
    echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $*" | tee -a "$LOG_FILE"
}

# ============== PREREQUISITES ==============
require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        error "Run as root: sudo $0"
        exit 1
    fi
}

setup_logging() {
    mkdir -p "$(dirname "$LOG_FILE")"
    mkdir -p "$PID_DIR"
    chown "$APP_USER":"$APP_USER" "$PID_DIR"
    chmod 750 "$PID_DIR"
    touch "$LOG_FILE"
    chmod 644 "$LOG_FILE"
    log "============================================"
    log "Starting deployment at $(date '+%Y-%m-%d %H:%M:%S')"
    log "============================================"
}

cmd_exists() {
    command -v "$1" >/dev/null 2>&1
}

check_prerequisites() {
    log "Checking prerequisites..."
    
    local missing=()
    cmd_exists git || missing+=("git")
    cmd_exists node || missing+=("nodejs")
    cmd_exists npm || missing+=("npm")
    cmd_exists curl || missing+=("curl")
    cmd_exists mysql || missing+=("mariadb-server")
    
    if [ ${#missing[@]} -gt 0 ]; then
        error "Missing required software: ${missing[*]}"
        log "Installing missing packages..."
        apt-get update -y
        
        # Install only what's missing
        for pkg in "${missing[@]}"; do
            case $pkg in
                nodejs)
                    apt-get install -y nodejs npm
                    ;;
                mariadb-server)
                    apt-get install -y mariadb-server
                    ;;
                *)
                    apt-get install -y "$pkg"
                    ;;
            esac
        done
        
        success "Missing packages installed"
    else
        success "All prerequisites installed"
    fi
}

# ============== MARIADB ==============
ensure_mariadb_running() {
    log "Ensuring MariaDB is running..."
    systemctl enable mariadb >/dev/null 2>&1 || true
    systemctl start mariadb
    
    if systemctl is-active --quiet mariadb; then
        success "MariaDB running"
    else
        error "MariaDB failed to start"
        exit 1
    fi
}

setup_database() {
    log "Setting up database..."
    
    mysql --protocol=socket -uroot <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQL
    
    mysql --protocol=socket -uroot "${DB_NAME}" <<SQL
CREATE TABLE IF NOT EXISTS data (
    id INT AUTO_INCREMENT PRIMARY KEY,
    name VARCHAR(255) NOT NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);
SQL
    
    success "Database ready: ${DB_NAME}"
}

# ============== GIT ==============
git_sync() {
    log "Syncing from Git..."
    
    sudo -u "$APP_USER" bash <<'EOFGIT'
set -e
REPO_DIR="/opt/multi_layer_app/multi_layer_application/multi_layer_app"
REPO_URL="git@github.com:Dopyno/multi_layer_app.git"
BRANCH="main"

if [[ -d "$REPO_DIR/.git" ]]; then
    echo "[INFO] Pulling latest changes..."
    cd "$REPO_DIR"
    BEFORE=$(git rev-parse --short HEAD)
    git stash --include-untracked 2>/dev/null || true
    git fetch --all --prune
    git checkout "$BRANCH"
    git pull --ff-only origin "$BRANCH" || git reset --hard origin/$BRANCH
    AFTER=$(git rev-parse --short HEAD)
    echo "Commit: ${BEFORE} → ${AFTER}"
else
    echo "[INFO] Cloning repository..."
    mkdir -p "$(dirname "$REPO_DIR")"
    git clone -b "$BRANCH" "$REPO_URL" "$REPO_DIR"
    cd "$REPO_DIR"
    echo "Cloned at commit: $(git rev-parse --short HEAD)"
fi
EOFGIT
    
    success "Git sync complete"
}

# ============== BUILD ==============
build_backend() {
    log "Building backend..."
    cd "${APP_DIR}/backend"
    sudo -u "$APP_USER" npm install --production
    success "Backend ready"
}

build_frontend() {
    log "Building frontend..."
    cd "${APP_DIR}/frontend"
    sudo -u "$APP_USER" npm install
    sudo -u "$APP_USER" npm run build
    success "Frontend built"
}

kill_listeners_on_port() {
    local port="$1"

    # List PIDs listening on TCP port
    local pids
    pids=$(lsof -tiTCP:"$port" -sTCP:LISTEN 2>/dev/null | sort -u || true)

    if [[ -n "$pids" ]]; then
        log "Killing processes listening on port ${port}: ${pids}"
        for p in $pids; do
            kill "$p" 2>/dev/null || true
        done
        sleep 1
        for p in $pids; do
            kill -9 "$p" 2>/dev/null || true
        done
    fi
}


# ============== PROCESS MANAGEMENT ==============
stop_services() {
    log "Stopping existing services..."

    # --- Stop backend by PID file ---
    if [[ -f "$BACKEND_PID" ]]; then
        local pid
        pid=$(<"$BACKEND_PID")
        if [[ -n "${pid}" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            sleep 2
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$BACKEND_PID"
    fi

    # --- Stop frontend by PID file ---
    if [[ -f "$FRONTEND_PID" ]]; then
        local pid
        pid=$(<"$FRONTEND_PID")
        if [[ -n "${pid}" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            sleep 2
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$FRONTEND_PID"
    fi

    # --- Fallback: kill anything listening on the ports (catches orphaned processes) ---
    for port in 5000 3000; do
        # Extract PIDs listening on the port (IPv4/IPv6)
        local pids
        pids=$(ss -ltnp 2>/dev/null | awk -v p=":${port}" '$4 ~ p {print $6}' | sed -E 's/.*pid=([0-9]+).*/\1/' | sort -u)

        if [[ -n "$pids" ]]; then
            log "Killing processes listening on port ${port}: ${pids}"
            for p in $pids; do
                kill "$p" 2>/dev/null || true
            done
            sleep 1
            for p in $pids; do
                kill -9 "$p" 2>/dev/null || true
            done
        fi
    done
kill_listeners_on_port 3000
kill_listeners_on_port 5000

    success "Services stopped"
}

start_services() {
    log "Starting services..."

    # Clear logs so we only see current run
    : > "${APP_DIR}/backend/app.log"
    : > "${APP_DIR}/frontend/app.log"

    # Start backend
    sudo -u "$APP_USER" bash -lc "
cd '${APP_DIR}/backend'
export NODE_ENV=production
export PORT=5000
export DB_HOST=localhost
export DB_NAME='${DB_NAME}'
export DB_USER='${DB_USER}'
export DB_PASS='${DB_PASS}'
export DB_PASSWORD='${DB_PASS}'
nohup node index.js >> '${APP_DIR}/backend/app.log' 2>&1 &
echo \$! > '${BACKEND_PID}'
"

    sleep 1
    if ! kill -0 "$(cat "$BACKEND_PID")" 2>/dev/null; then
        error "Backend exited immediately after start"
        log "Backend logs (last 120 lines):"
        tail -n 120 "${APP_DIR}/backend/app.log" || true
        exit 1
    fi
    log "Backend started (PID: $(<"$BACKEND_PID"))"

    # Start frontend
    sudo -u "$APP_USER" bash -lc "
cd '${APP_DIR}/frontend'
export NODE_ENV=production
export PORT=3000
nohup npm run start >> '${APP_DIR}/frontend/app.log' 2>&1 &
echo \$! > '${FRONTEND_PID}'
"

    sleep 1
    if ! kill -0 "$(cat "$FRONTEND_PID")" 2>/dev/null; then
        warn "Frontend exited immediately after start"
        log "Frontend logs (last 120 lines):"
        tail -n 120 "${APP_DIR}/frontend/app.log" || true
    else
        log "Frontend started (PID: $(<"$FRONTEND_PID"))"
    fi

    success "Services started"
}

# ============== HEALTH CHECKS ==============
health_check() {
    log "Running health checks..."
    
    sleep 5
    
    # Check backend
    if curl -f -s http://localhost:5000/api/data >/dev/null 2>&1; then
        success "✓ Backend responding on port 5000"
    else
        error "✗ Backend health check failed"
        log "Backend logs:"
        tail -20 "${APP_DIR}/backend/app.log" 2>/dev/null || echo "No logs"
        return 1
    fi
    
    # Check frontend
    if curl -f -s http://localhost:3000 >/dev/null 2>&1; then
        success "✓ Frontend responding on port 3000"
	if [[ -f "$FRONTEND_PID" ]] && ! kill -0 "$(cat "$FRONTEND_PID")" 2>/dev/null; then
    error "Frontend process is not running (port 3000 is served by another process)."
    exit 1
fi

    else
        warn "✗ Frontend health check failed"
        log "Frontend logs:"
        tail -20 "${APP_DIR}/frontend/app.log" 2>/dev/null || echo "No logs"
    fi
    
    # Show process status
    log "Process Status:"
    if [[ -f "$BACKEND_PID" ]]; then
        local backend_pid=$(<"$BACKEND_PID")
        if kill -0 "$backend_pid" 2>/dev/null; then
            log "  Backend:  Running (PID: $backend_pid)"
        else
            error "  Backend:  Dead"
        fi
    fi
    
    if [[ -f "$FRONTEND_PID" ]]; then
        local frontend_pid=$(<"$FRONTEND_PID")
        if kill -0 "$frontend_pid" 2>/dev/null; then
            log "  Frontend: Running (PID: $frontend_pid)"
        else
            warn "  Frontend: Dead"
        fi
    fi
}

# ============== CLEANUP ==============
cleanup() {
    log "Cleaning up..."
    find "${APP_DIR}" -name "*.log" -mtime +7 -delete 2>/dev/null || true
    success "Cleanup complete"
}

# ============== MAIN ==============
main() {
    require_root
    setup_logging
    
    log "=========================================="
    log "Multi-layer Application Deployment"
    log "Repository: $REPO_URL"
    log "=========================================="
    
    check_prerequisites
    ensure_mariadb_running
    setup_database
    git_sync
    build_backend
    build_frontend
    stop_services
    start_services
    health_check
    cleanup
    
    log "=========================================="
    success "🎉 Deployment completed!"
    log "=========================================="
    echo ""
    log "Access your application:"
    log "  Frontend: http://localhost:3000"
    log "  Backend:  http://localhost:5000"
    echo ""
    log "Check status:"
    log "  ps aux | grep node"
    log "  tail -f ${APP_DIR}/backend/app.log"
    log "  tail -f ${APP_DIR}/frontend/app.log"
    echo ""
    log "Stop services:"
    log "  sudo kill \$(cat $BACKEND_PID)"
    log "  sudo kill \$(cat $FRONTEND_PID)"
}

trap 'error "Deployment failed on line $LINENO"; exit 1' ERR

main "$@"
