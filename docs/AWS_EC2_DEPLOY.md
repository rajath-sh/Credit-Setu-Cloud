# Deploying CreditSetu Directly on AWS EC2 (Easiest Cloud Setup)

This guide runs the full CreditSetu application (FastAPI + React dashboard + SQLite + Credit Assistant + Regulatory RAG + eSpeak NG) on **one Ubuntu EC2 server** using Nginx on port 80 and `systemd` in the background.

No Docker, RDS, S3, or extra AWS services are required, and the app **stays running 24/7 even after you close the AWS browser tab or turn off your computer**.

---

## Step 1: Launch One EC2 Instance in AWS Console

1. Sign in to the AWS Console and search for **EC2**, then click **Launch instance**.
2. Fill in only these settings:
   - **Name**: `creditsetu`
   - **Application and OS Images (AMI)**: **Ubuntu** → **Ubuntu Server 24.04 LTS**
   - **Instance type**: **`t3.small`** (2 vCPU, 2 GB RAM — recommended; `t3.micro` also works since the setup script adds swap, but `t3.small` is much smoother)
   - **Key pair (login)**: Choose an existing key pair, create a new one, or select **Proceed without a key pair** if you only plan to use the AWS browser terminal.
   - **Network settings (Firewall / Security Group)**: Check:
     - **Allow SSH traffic from** (for EC2 Instance Connect)
     - **Allow HTTP traffic from the internet** (Port 80 — required to open the website!)
     - *(Optional)* **Allow HTTPS traffic from the internet** (Port 443)
   - **Configure storage**: Change `8 GiB` to **`20 GiB` gp3** (Python ML libraries + Node build need ~10–12 GB).
3. Click **Launch instance**.

---

## Step 2: Open AWS's Built-In Browser Terminal (No Extra Tools Needed)

1. Go to **EC2 → Instances**, wait until **Instance state** says **Running**.
2. Select your `creditsetu` instance and click **Connect** (top button).
3. Stay on the **EC2 Instance Connect** tab and click **Connect**.
   - A Linux terminal opens directly inside your browser tab.

---

## Step 3: Clone & Run the One-Command Setup Script

Paste these commands into that AWS browser terminal (replace `<YOUR-REPO-URL>` and `YOUR_GEMINI_KEY`):

```bash
git clone <YOUR-REPO-URL> creditsetu
cd creditsetu
GEMINI_API_KEY="YOUR_GEMINI_KEY" bash deploy/aws/setup_ec2.sh
```

> **Note:** If you don't want to paste your Gemini key in the command history, run `bash deploy/aws/setup_ec2.sh` without it, then edit `.env` (`nano .env`) and run `sudo systemctl restart creditsetu`.

The script takes ~3–5 minutes and automatically:
- Installs Python, Nginx, Node.js 22, and `espeak-ng`
- Builds the React frontend (`frontend/dist`)
- Trains the credit model bundle (`models/creditsetu_model.joblib`)
- Loads the pre-seeded unified demo SQLite database (`deploy/seed/creditsetu-unified.sqlite3`)
- Configures `.env` for direct HTTP EC2 access (`COOKIE_SECURE=0`, persistent `SECRET_KEY`)
- Registers and starts **`creditsetu.service`** via `systemd` (runs forever in the background & restarts on reboot)
- Configures **Nginx** on port `80` with SSE & WebSocket support

---

## Step 4: Open Your Live Website & Close the AWS Tab

At the end of the script, it prints:

```text
Open in browser: http://<YOUR-EC2-PUBLIC-IP>
```

Copy that `http://...` URL (make sure it is **`http://`**, not `https://`) and open it in your browser.
You can now **close the AWS Instance Connect tab and shut down your computer** — `systemd` keeps the app running continuously on EC2.

---

## Useful Commands Later (Optional)

- **Check if server is running:** `sudo systemctl status creditsetu`
- **View live logs:** `sudo journalctl -u creditsetu -f`
- **Update code after pushing to GitHub:**
  ```bash
  cd ~/creditsetu && git pull && bash deploy/aws/setup_ec2.sh
  ```
- **Update `.env` (for example, `GEMINI_API_KEY`):**
  ```bash
  nano ~/creditsetu/.env
  sudo systemctl restart creditsetu
  ```
