# Ansible Nginx EC2

Provision an AWS EC2 instance with **Terraform**, then configure it as an **Nginx** web server with **Ansible**.

Provisioning (Terraform) and configuration (Ansible) are kept separate: Terraform owns the cloud resources, and Ansible owns what runs on the server.

![Deployed page](screenshots/deployed-page.png)

## Architecture

```
 Local machine (WSL)                          AWS eu-north-1 (default VPC)
 ┌──────────────────┐   terraform apply     ┌───────────────────────────────────┐
 │ terraform/       │ ────────────────────▶ │ Security group ansible-nginx-ec2-sg│
 │ ansible/         │                       │  22/tcp  ← my IP /32 only          │
 │ ~/.ssh/ansible-  │   ansible-playbook    │  80/tcp  ← 0.0.0.0/0               │
 │   nginx-ec2      │ ── SSH (key auth) ──▶ │ ┌───────────────────────────────┐ │
 └──────────────────┘                       │ │ EC2 t3.micro, Ubuntu 24.04    │ │
                                            │ │ Nginx → /var/www/html         │ │
          Browser ─────── HTTP :80 ───────▶ │ └───────────────────────────────┘ │
                                            └───────────────────────────────────┘
```

## Repository layout

```
terraform/
  versions.tf        provider + version constraints
  variables.tf       region, instance type, key path, SSH CIDR
  main.tf            AMI lookup, key pair, security group, EC2 instance
  outputs.tf         public IP, SSH command, website URL
ansible/
  ansible.cfg        local Ansible settings (inventory path, SSH options)
  inventory.ini      EC2 public IP, SSH user and private key
  playbook.yml       the configuration playbook
  files/index.html   custom page deployed to the web root
screenshots/         browser screenshot of the deployed page
```

## Infrastructure setup

| Resource | Details |
|---|---|
| AMI | Latest Canonical Ubuntu 24.04 LTS (`099720109477` owner filter) |
| Instance | `t3.micro` (free tier eligible in eu-north-1), public IP, encrypted 8 GB gp3 root volume, IMDSv2 enforced |
| Key pair | `ansible-nginx-ec2-key`, uploaded from local `~/.ssh/ansible-nginx-ec2.pub` |
| Security group | **22/tcp** from my public IP (`/32`) only. **80/tcp** from anywhere. All egress allowed so `apt` works. |

Restricting SSH to a single `/32` instead of `0.0.0.0/0` keeps port 22 hidden from internet-wide brute-force scanners. Only HTTP is public.

## How to run it

### Prerequisites
- AWS CLI configured (`aws configure`), plus Terraform ≥ 1.5 and Ansible ≥ 2.14
- An SSH key pair just for this project:
  ```bash
  ssh-keygen -t ed25519 -f ~/.ssh/ansible-nginx-ec2 -C "ansible-nginx-ec2"
  ```

### 1. Provision with Terraform
```bash
cd terraform
echo "ssh_allowed_cidr = \"$(curl -s https://checkip.amazonaws.com)/32\"" > terraform.tfvars
terraform init
terraform plan -out=tfplan
terraform apply tfplan
terraform output public_ip
```

`terraform.tfvars` holds your personal IP and is git-ignored.

### 2. Configure with Ansible
Put the public IP in `ansible/inventory.ini` under `[web]`, then:
```bash
cd ansible
ansible web -m ping            # confirm SSH key auth works
ansible-playbook playbook.yml
```

### 3. Validate
Open `http://<public_ip>` in a browser, or:
```bash
curl -I http://<public_ip>     # expect HTTP/1.1 200 OK
```

### Teardown
```bash
cd terraform && terraform destroy
```

## What the playbook does

| # | Task | Module |
|---|---|---|
| 1 | Refresh the apt cache and upgrade all packages | `apt` (`upgrade: dist`, `cache_valid_time: 3600`) |
| 2 | Reboot only if `/var/run/reboot-required` exists | `stat` + `reboot` |
| 3 | Install Nginx | `apt` (`state: present`) |
| 4 | Start Nginx and enable it at boot | `service` (`started`, `enabled`) |
| 5 | Deploy `files/index.html` to `/var/www/html` | `copy`, which notifies the reload handler |
| 6 | Remove the default `index.nginx-debian.html` | `file` (`state: absent`) |
| 7 | Check that `http://localhost` serves the custom page | `uri` (post-task) |

The playbook reloads Nginx through a **handler**, so the reload only happens when the HTML actually changes.

## Idempotency

Every task describes a *desired state*, not a list of commands, so running the playbook again changes nothing unless the server has drifted:

```
# first run (before the reboot task was added)
PLAY RECAP  13.60.30.197 : ok=8  changed=5  unreachable=0  failed=0
# second run
PLAY RECAP  13.60.30.197 : ok=8  changed=0  unreachable=0  failed=0  skipped=1
```

`changed=0` on the second run shows the server already matches the playbook. If someone edits `index.html` by hand on the server, the next run puts the managed version back, which corrects configuration drift.

## Troubleshooting

### 1. `ssh: connect to host … port 22: Connection timed out`
**Cause:** My home ISP gave me a new public IP. The security group still allowed SSH only from the old `/32`, so AWS dropped the packets. A timeout, rather than "connection refused", points to a firewall or security group problem, not the SSH daemon.

**Fix:**
```bash
curl -s https://checkip.amazonaws.com   # compare with ssh_allowed_cidr in terraform.tfvars
# update terraform.tfvars, then:
terraform plan -out=tfplan && terraform apply tfplan
```
The security group rule updates in place, and the instance is not touched.

### 2. `terraform plan` wanted to destroy and recreate the instance
**Cause:** The AMI data source uses `most_recent = true`. When Canonical published a newer Ubuntu 24.04 image, the AMI ID changed, and `ami` forces replacement. A routine security group change would have destroyed the server and given it a new public IP.

**Fix:** In `main.tf`, tell Terraform to ignore AMI drift on the existing instance:
```hcl
lifecycle {
  ignore_changes = [ami]
}
```
After that, the plan was `0 to add, 1 to change, 0 to destroy`. **Lesson:** always read the plan before applying it.

### 3. Reboot pending after package upgrade
**Cause:** `apt dist-upgrade` installed a new kernel, which creates `/var/run/reboot-required`.

**Fix:** The playbook checks for that file and uses the `reboot` module only when it exists. Ansible waits for SSH to come back, then continues. This also confirmed that Nginx comes back on its own after a reboot (`enabled: true`).

### 4. Host key prompt on first connection
A new EC2 instance has an unknown host key, which would stall Ansible at a yes/no prompt. In this lab, `ansible.cfg` sets `host_key_checking = False`. In production, you would pre-populate `known_hosts` instead.

### Other checks
```bash
ssh -i ~/.ssh/ansible-nginx-ec2 ubuntu@<public_ip>   # can I reach it at all?
ansible web -m ping -vvv                             # verbose SSH debug
sudo systemctl status nginx                          # on the server
sudo tail /var/log/nginx/error.log                   # on the server
```
Private key permissions must be `600` (`chmod 600 ~/.ssh/ansible-nginx-ec2`), or SSH refuses to use the key.
