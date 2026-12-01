# proxmox pi dashboard

<img width="4027" height="1835" alt="dashboard" src="https://github.com/user-attachments/assets/20d175ab-ad3a-49b2-897a-b8cf1a1f229b" />

a lightweight status dashboard for monitoring my proxmox host and its vms/lxc container services, displayed on a geeekpi 2u rack monitor and powered by a raspberry pi 5 running piOS.

## how it works

1. **collect and push metrics** (`prox-scrape.bash`): a simple bash script that runs on the proxmox host shell via a cron job every 30 seconds. it gathers host and guest metrics such as IDs, status, ip addresses, network bridges etc and writes them to the `rex-proxmox.json` file, located in an nginx container that i run (overwriting the `rex-proxmox.json` every 30 secs for updated metrics).
 
2. **render ui** (`index.html`): served by nginx and fetched by the browser using html, css and javascript to display information i want to see about all  my proxmox services, as well as pop-up notifications when services come online/offline.

3. **display hardware**: a raspberry pi 5 running raspberry piOS opens the dashboard in chromium kiosk mode on a geeekpi 2u rack monitor.

---

<p align="left">
  <img src="https://github.com/user-attachments/assets/dcc8006d-8c7b-422e-bdca-e6cc160aab65" alt="cron" height="80" align="left" />
  <img src="https://github.com/user-attachments/assets/f2fb3732-c394-4a52-abca-5eee16ebe972" alt="proxmox" height="80" align="right" />
</p>
<br clear="all" />
