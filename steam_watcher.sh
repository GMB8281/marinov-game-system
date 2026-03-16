#!/bin/bash
LOG="/tmp/steam_watcher.log"
echo "--- Vigilante iniciado em $(date) ---" > $LOG

while true; do
    if [ -f /tmp/steam_trigger ]; then
        echo "[$(date)] Gatilho detectado!" >> $LOG

        # Remove o gatilho imediatamente (absorve múltiplos eventos do udev)
        rm -f /tmp/steam_trigger

        # Verifica se o monitor_and_cleanup do .SteamBigPicture.sh já está ativo
        if [ -f /tmp/steam_tv_monitor.pid ] && kill -0 "$(cat /tmp/steam_tv_monitor.pid)" 2>/dev/null; then
            echo "[$(date)] Sessão Steam TV já ativa (PID: $(cat /tmp/steam_tv_monitor.pid)). Gatilho ignorado." >> $LOG
        else
            echo "[$(date)] Nenhuma sessão ativa. Iniciando steam_bigpicture.service..." >> $LOG
            systemctl --user start steam_bigpicture.service >> $LOG 2>&1
            echo "[$(date)] Serviço iniciado." >> $LOG
        fi

        # Pausa para absorver eventuais re-disparos do udev
        sleep 5
    fi
    sleep 1
done
