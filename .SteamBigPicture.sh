#!/bin/bash
# =============================================================================
# --- CONFIGURAÇÃO ---
# =============================================================================

# -- Configurações do Usuário --
TV_IP="192.168.0.15"       # IP da sua TV
TV_PORT="20060"            # Porta para o protocolo de controle da TV (SSIP)
TV_MAC="XX:XX:XX:XX:XX:XX" # Endereço MAC da sua TV

MONITOR_PC="HDMI-1"        # Seu monitor principal
MONITOR_TV="DP-1"          # Sua TV

MONITOR_PC_MODE="1920x1080@179.961" # Modo do monitor do PC
MONITOR_TV_MODE="1920x1080@60.000"  # Modo da TV

# -- Comandos da TV (protocolo SSIP) --
CMD_LIGA_HDMI4=$'*SCINPT0000000100000004\n'
CMD_VOLTA_HDMI1=$'*SCINPT0000000100000001\n'
CMD_DESLIGA_TV=$'*SCPOWR0000000000000000\n'

# -- Arquivos de Controle (não precisa editar) --
PID_FILE="/tmp/steam_tv_monitor.pid"
LOG_FILE="/tmp/steam_tv_monitor.log"
STEAM_PID_FILE="/tmp/steam_bigpicture.pid"

# =============================================================================
# --- LÓGICA DO SCRIPT ---
# =============================================================================

# Função para registrar mensagens com data e hora
log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1"
}

# Função para parar uma instância anterior do monitor
kill_existing_monitor() {
    if [ -f "$PID_FILE" ]; then
        local old_pid
        old_pid=$(cat "$PID_FILE")
        if ps -p "$old_pid" > /dev/null 2>&1; then
            log "Monitor de uma instância anterior encontrado (PID: $old_pid). Encerrando..."
            kill "$old_pid" 2>/dev/null
        fi
        rm -f "$PID_FILE"
    fi
}

# Função para verificar se os programas necessários estão instalados
check_dependencies() {
    for cmd in gnome-monitor-config wol nc xdotool; do
        if ! command -v "$cmd" &> /dev/null; then
            log "ERRO: Dependência não encontrada: '$cmd'. Por favor, instale-a."
            exit 1
        fi
    done
}

# Função para enviar um comando para a TV via TCP (apenas uma tentativa)
send_tv_command() {
    local cmd="$1"
    printf "%b" "$cmd" | timeout 2 nc -w 1 "$TV_IP" "$TV_PORT" >/dev/null 2>&1
    log "Comando para a TV enviado."
}

# Função para configurar os monitores
switch_to_monitor() {
    local primary_monitor="$1"
    local primary_mode="$2"
    log "Configurando para monitor único: ATIVO=$primary_monitor (Modo: $primary_mode)"
    gnome-monitor-config set -Lp -M "$primary_monitor" -m "$primary_mode"
    if [ $? -ne 0 ]; then
        log "ERRO: Falha ao configurar os monitores. Tentando método alternativo..."
        # Método alternativo usando gdbus
        gdbus call --session \
          --dest org.gnome.Mutter.DisplayConfig \
          --object-path /org/gnome/Mutter/DisplayConfig \
          --method org.gnome.Mutter.DisplayConfig.ApplyMonitorsConfig \
          1 2 "[[(0, 0, 1.0, 0, true, [('$primary_monitor', {})])]]" {} > /dev/null 2>&1
    fi
}

# Função para verificar se o Steam Big Picture está ativo (detecção melhorada)
is_bigpicture_active() {
    # Primeiro, verifica se o processo Steam está ativo
    if ! pgrep -x "steam" > /dev/null; then
        return 1
    fi
    
    # Tenta encontrar a janela pelo título exato
    if xdotool search --name "Steam - Modo Big Picture" > /dev/null 2>&1; then
        return 0
    fi
    
    # Tenta encontrar a janela pela classe
    if xdotool search --class "steam" > /dev/null 2>&1; then
        # Verifica se alguma janela do Steam tem "Big Picture" no título
        for window_id in $(xdotool search --class "steam" 2>/dev/null); do
            window_name=$(xdotool getwindowname "$window_id" 2>/dev/null)
            if echo "$window_name" | grep -qi "big picture"; then
                return 0
            fi
        done
    fi
    
    # Fallback: verifica se o Steam foi iniciado por este script
    if [ -f "$STEAM_PID_FILE" ]; then
        local steam_pid=$(cat "$STEAM_PID_FILE")
        if ps -p "$steam_pid" > /dev/null 2>&1; then
            # Se o Steam foi iniciado por este script, assume que está no Big Picture
            return 0
        fi
    fi
    
    return 1
}

# Função que monitora o Steam e reverte tudo quando ele é fechado
monitor_and_cleanup() {
    log "Monitor: Iniciando verificação do Steam Big Picture..."
    
    # Aguarda o Big Picture iniciar (máximo 10 segundos)
    local wait_count=0
    while [ $wait_count -lt 20 ] && ! is_bigpicture_active; do
        sleep 0.5
        wait_count=$((wait_count + 1))
    done

    if is_bigpicture_active; then
        log "Monitor: Steam Big Picture detectado com sucesso."
    else
        log "Monitor: Não foi possível detectar o Big Picture, mas continuando o monitoramento."
    fi

    # Monitora o Big Picture
    while is_bigpicture_active; do
        sleep 1
    done

    log "Monitor: Steam Big Picture foi fechado! Revertendo configurações..."

    # Volta para o monitor do PC
    switch_to_monitor "$MONITOR_PC" "$MONITOR_PC_MODE"
    log "Monitor: Exibição retornada para o monitor do PC."

    # Muda a TV para HDMI 1 e desliga (sem delays entre comandos)
    log "Monitor: Enviando comandos para TV -> Mudar para HDMI 1 e Desligar..."
    send_tv_command "$CMD_VOLTA_HDMI1"
    send_tv_command "$CMD_DESLIGA_TV"

	ryzenadj --tctl-temp=65 --stapm-limit=15000 --fast-limit=15000 --slow-limit=15000
    # Remove os arquivos de controle
    rm -f "$PID_FILE" "$STEAM_PID_FILE"
    
    log "Monitor: Processo de limpeza finalizado."
    exit 0
}

# --- EXECUÇÃO PRINCIPAL ---

sleep 5

log "Iniciando script Steam TV..."

# Limpa processos anteriores
kill_existing_monitor

# Limpa o log antigo
>"$LOG_FILE"

# Verifica dependências
check_dependencies

# Envia Wake-on-LAN
log "Enviando pacote Wake-on-LAN para $TV_MAC..."
wol "$TV_MAC" >/dev/null 2>&1
sleep 2

# Seleciona HDMI 4 na TV (apenas uma tentativa)
log "Selecionando entrada HDMI 4 na TV..."
send_tv_command "$CMD_LIGA_HDMI4"

# Muda para a TV
switch_to_monitor "$MONITOR_TV" "$MONITOR_TV_MODE"
log "Exibição do desktop alterada para a TV."

ryzenadj --tctl-temp=92 --stapm-limit=32000 --fast-limit=45000 --slow-limit=45000

# Abre o Steam em modo Big Picture
log "Abrindo Steam em modo Big Picture..."
steam steam://open/bigpicture >/dev/null 2>&1 &

# Salva o PID do Steam para referência futura
STEAM_PID=$!
echo $STEAM_PID > "$STEAM_PID_FILE"

# Inicia o monitor em segundo plano
log "Iniciando monitor em segundo plano. Detalhes em: $LOG_FILE"
monitor_and_cleanup >> "$LOG_FILE" 2>&1 &

# Salva o PID do processo monitor
MONITOR_PID=$!
echo $MONITOR_PID > "$PID_FILE"

log "Script principal finalizado. O monitoramento está ativo em segundo plano (PID: $MONITOR_PID)."
log "Para parar o monitor manualmente: kill $MONITOR_PID"

# Script termina aqui, liberando o terminal
exit 0
