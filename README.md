# SmartThings VeSync / Levoit Smart Humidifier LAN Bridge & Edge Driver

> **Disclaimer:** This is an unofficial community integration and is not affiliated with, endorsed by, or supported by VeSync Co., Ltd., Levoit, or Samsung SmartThings.

Control your **Levoit Smart Humidifiers** (`Classic 300S`, `Dual 200S`, `LV600S`, `OasisMist 450S / 600S / 1000S`) directly inside SmartThings via a lightweight Raspberry Pi LAN Bridge + SmartThings Edge Driver—with dedicated **Mist Level (1–9)**, **Target Humidity (30–80%)**, **Humidifier Mode (`Manual` / `Auto` / `Sleep`)**, live **Humidity Sensor**, and **Water Tank Status** (`OK` / `Empty / Refill Needed`) that will **never** trigger false SmartThings Home Monitor leak alarms.

## Quick Links
- **GitHub Repository:** [https://github.com/Wajo357/smartthings-vesync-bridge](https://github.com/Wajo357/smartthings-vesync-bridge)
- **SmartThings Edge Channel Invite:** [Enroll in the Wajo357 Shared Edge Channel](https://bestow-regional.api.smartthings.com/invite/WnlLK5ZN3B2K) (Install **VeSync Levoit Humidifier Local Bridge**)
- **Edge Driver Source Code:** [`edge-driver/`](https://github.com/Wajo357/smartthings-vesync-bridge/tree/main/edge-driver)
- **Raspberry Pi Bridge Source Code:** [`bridge/`](https://github.com/Wajo357/smartthings-vesync-bridge/tree/main/bridge)
- **License:** [MIT License](https://github.com/Wajo357/smartthings-vesync-bridge/blob/main/LICENSE)

## Features
- **Single Combined Primary Device:** Your primary Levoit humidifier acts as both the LAN bridge and the humidifier device (saving device slots on your hub); any additional humidifiers on your account auto-spawn as child devices.
- **Full Humidifier Controls:**
  - **Power Switch (`switch`):** Turn the humidifier `On` or `Off` from SmartThings or Routines.
  - **Humidifier Mode (`yellowdrum27443.humidifierMode`):** Switch between `Manual`, `Auto`, and `Sleep` modes.
  - **Mist Level Slider (`yellowdrum27443.mistLevel`):** Set mist output (`1–9`) directly on the device card or in Routines.
  - **Target Humidity Slider (`yellowdrum27443.targetHumidity`):** Set auto-target humidity (`30–80%`).
- **Live Sensors Without False Leak Alarms:**
  - **Current Room Humidity (`relativeHumidityMeasurement`):** Live room humidity `%` for triggering SmartThings Routines.
  - **Water Tank Status (`yellowdrum27443.waterTank`):** Reports `OK` or `Empty / Refill Needed` without using `waterSensor` (so SmartThings Home Monitor never triggers flood alarms).
- **Zero UI Flicker:** Delta-only capability event emission (`emit_delta`), 8-second optimistic command holds, and non-blocking LAN command dispatch (`<15 ms`).

## Sample SmartThings Routines
- **Bedtime Quiet Sleep Mode:** *If* time is `10:00 PM` → *Then* turn **On** **Classic 300S** and set **Humidifier Mode** to `Sleep`.
- **Dry Winter Auto-Boost:** *If* **Classic 300S** humidity drops below `38%` → *Then* turn **On**, set **Humidifier Mode** to `Auto`, and set **Target Humidity** to `50%`.
- **Water Tank Refill Notification:** *If* **Classic 300S** **Water Tank** changes to `Empty / Refill Needed` → *Then* send a push notification: *"Levoit Humidifier water tank is empty — time to refill!"*
- **Away Energy Saver:** *If* SmartThings Location Mode changes to `Away` → *Then* turn **Off** **Classic 300S**.

## Setup Guide

### 1. Install the Bridge on Raspberry Pi
```bash
git clone https://github.com/Wajo357/smartthings-vesync-bridge.git
cd smartthings-vesync-bridge/bridge
chmod +x install.sh
./install.sh
```
Enter your VeSync account email and password when prompted. *(Credentials are saved locally with `chmod 600` permissions and excluded from Git.)*

### 2. Install the SmartThings Edge Driver
1. Open the [Wajo357 Shared Edge Channel](https://bestow-regional.api.smartthings.com/invite/WnlLK5ZN3B2K), enroll your hub, and install **VeSync Levoit Humidifier Local Bridge**.
2. In the SmartThings app, tap **+ → Add device → Scan for nearby devices**.
3. Your Levoit humidifier will appear automatically with all controls and sensors.

## Troubleshooting
- **Bridge not found during scan:** Open your humidifier device → **Settings (⋮)** in the SmartThings app and enter your Raspberry Pi's static IP in **Pi Bridge IP Override**.
- **Check Pi service logs:**
  ```bash
  sudo journalctl -u vesync-bridge.service -n 50 --no-pager
  ```

## License
Distributed under the [MIT License](https://github.com/Wajo357/smartthings-vesync-bridge/blob/main/LICENSE).
