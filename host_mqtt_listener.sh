#!/bin/bash
# wg_mqtt_listener.sh
#
# Dieses Skript kombiniert WireGuard-Funktionalität mit einem MQTT-Listener.
# Es abonniert das Topic "host/com" und reagiert auf folgende JSON-Befehle:
#   {"VPN-install": true}  → Installiert notwendige Pakete, kopiert die Konfigurationsdatei
#                             von /home/pi/ycontrol-data/VPN/wireguard.conf nach /etc/wireguard/
#                             und startet das Interface.
#   {"VPN-remove": true}   → Stoppt und entfernt das laufende WireGuard-Interface.
#   {"Host-reboot": true}  → Startet einen Host-Neustart.
#
# Rückmeldungen aller Befehle werden an "host/resp" gesendet.
# Zusätzlich sendet ein Hintergrundprozess jede Minute den aktuellen Status an "host/stat":
#   0: Kein Interface aktiv (WireGuard nicht konfiguriert)
#   1: Interface aktiv (WireGuard läuft)
#   2: Fehler (wird bei Befehlsverarbeitung gesendet)
#
# Voraussetzungen:
#   - mosquitto-clients müssen installiert sein (mosquitto_sub, mosquitto_pub).
#   - Der MQTT-Broker (z. B. im Node‑RED-Container) wird über Port 1883 an den Host gemappt.
#   - Die WireGuard-Konfigurationsdatei liegt unter:
#         /home/pi/ycontrol-data/VPN/wireguard.conf

### WireGuard-Funktionen ###

install_packages() {
    echo "Überprüfe und installiere erforderliche Pakete..."
    for pkg in wireguard iptables resolvconf; do
        if ! dpkg -l | grep -qw "$pkg"; then
            sudo apt update
            sudo apt install -y "$pkg"
        else
            echo "$pkg ist bereits installiert."
        fi
    done
}

start_wireguard() {
    CONFIG_FILE="/home/pi/ycontrol-data/VPN/wireguard.conf"
    if [ -f "$CONFIG_FILE" ]; then
        echo "Verwende Konfigurationsdatei: $CONFIG_FILE"
        if [[ "$1" =~ ^(ja|j|yes|y)$ ]]; then
            INTERFACE_NAME=$(basename "$CONFIG_FILE" .conf)
            sudo cp "$CONFIG_FILE" /etc/wireguard/
            sudo systemctl enable "wg-quick@$INTERFACE_NAME"
            sudo systemctl start "wg-quick@$INTERFACE_NAME"
            echo "WireGuard wurde mit der Konfigurationsdatei $CONFIG_FILE gestartet."
            echo "Aktueller WireGuard-Status:"
            sudo wg show
        else
            echo "Abgebrochen. Kein Interface gestartet."
        fi
    else
        echo "Konfigurationsdatei $CONFIG_FILE nicht gefunden."
    fi
}

remove_wireguard() {
    if sudo wg show | grep -q 'interface'; then
        INTERFACE_NAME=$(sudo wg show interfaces)
        sudo systemctl stop "wg-quick@$INTERFACE_NAME"
        sudo systemctl disable "wg-quick@$INTERFACE_NAME"
        sudo rm "/etc/wireguard/$INTERFACE_NAME.conf"
        echo "WireGuard-Interface $INTERFACE_NAME wurde entfernt."
    else
        echo "Kein laufendes WireGuard-Interface gefunden."
    fi
}

### Status-Prüffunktion ###
check_status() {
    if sudo wg show | grep -q 'interface'; then
         echo 1
    else
         echo 0
    fi
}

### MQTT Listener-Konfiguration ###
MQTT_BROKER="127.0.0.1"
MQTT_PORT="1883"
COM_TOPIC="host/com"
RESP_TOPIC="host/resp"
STAT_TOPIC="host/statVPN"

echo "Starte MQTT Listener, abonniere Topic: $COM_TOPIC"

# Hintergrundprozess: Sende jede Minute den aktuellen Status an STAT_TOPIC
(
  while true; do
    status=$(check_status)
    mosquitto_pub -h "$MQTT_BROKER" -p "$MQTT_PORT" -t "$STAT_TOPIC" -m "$status"
    sleep 60
  done
) &

# Hauptprozess: Abonniere COM_TOPIC und verarbeite Befehle
mosquitto_sub -h "$MQTT_BROKER" -p "$MQTT_PORT" -t "$COM_TOPIC" | while read -r line; do
    if echo "$line" | grep -q '"VPN-install":[[:space:]]*true'; then
        echo "Installationsauftrag empfangen – starte Installation..."
        output=$( { 
            install_packages 
            start_wireguard "ja"; 
        } 2>&1 )
        echo "Installation abgeschlossen, sende Rückmeldung..."
        mosquitto_pub -h "$MQTT_BROKER" -p "$MQTT_PORT" -t "$RESP_TOPIC" -m "$output"
        status=$(check_status)
        mosquitto_pub -h "$MQTT_BROKER" -p "$MQTT_PORT" -t "$STAT_TOPIC" -m "$status"
    elif echo "$line" | grep -q '"VPN-remove":[[:space:]]*true'; then
        echo "Deinstallationsauftrag empfangen – entferne WireGuard Interface..."
        output=$( remove_wireguard 2>&1 )
        echo "Entfernung abgeschlossen, sende Rückmeldung..."
        mosquitto_pub -h "$MQTT_BROKER" -p "$MQTT_PORT" -t "$RESP_TOPIC" -m "$output"
        status=$(check_status)
        mosquitto_pub -h "$MQTT_BROKER" -p "$MQTT_PORT" -t "$STAT_TOPIC" -m "$status"
    elif echo "$line" | grep -q '"Host-reboot":[[:space:]]*true'; then
        echo "Reboot-Auftrag empfangen – starte Neustart..."
        # Sende eine Rückmeldung bevor der Neustart erfolgt.
        mosquitto_pub -h "$MQTT_BROKER" -p "$MQTT_PORT" -t "$RESP_TOPIC" -m "Neustart wird eingeleitet..."
        # Optional: Warte kurz, damit die Rückmeldung gesendet wird
        sleep 2
        sudo reboot
    else
        echo "Empfangene Nachricht: $line"
        mosquitto_pub -h "$MQTT_BROKER" -p "$MQTT_PORT" -t "$RESP_TOPIC" -m "Unbekannte Nachricht: $line"
        mosquitto_pub -h "$MQTT_BROKER" -p "$MQTT_PORT" -t "$STAT_TOPIC" -m "2"
    fi
done
