# Ansible Nginx EC2

Provision an AWS EC2 instance with **Terraform**, then configure it as an **Nginx** web server using **Ansible roles**, with **Ansible Vault** for secrets and separate **dev / prod** environments.

Provisioning (Terraform) and configuration (Ansible) are kept separate: Terraform owns the cloud resources, and Ansible owns what runs on the server.

![Deployed page](screenshots/deployed-page.png)

## Architecture

```
 Local machine (WSL)                          AWS eu-north-1 (default VPC)
 ┌──────────────────┐   terraform apply     ┌────────────────────────────────────┐
 │ terraform/       │ ────────────────────▶ │ Security group ansible-nginx-ec2-sg│
 │ ansible/         │                       │  22/tcp  ← my IP /32 only          │
 │ ~/.ssh/ansible-  │   ansible-playbook    │  80/tcp  ← 0.0.0.0/0               │
 │   nginx-ec2      │ ── SSH (key auth) ──▶ │ ┌────────────────────────────────┐ │
 │ .vault_pass      │                       │ │ EC2 t3.micro, Ubuntu 24.04     │ │
 └──────────────────┘                       │ │ role common → OS baseline      │ │
                                            │ │ role nginx  → site + /status   │ │
          Browser ─────── HTTP :80 ───────▶ │ └────────────────────────────────┘ │
                                            └────────────────────────────────────┘
```

## Repository layout

```
terraform/
  versions.tf              provider + version constraints
  variables.tf             region, instance type, key path, SSH CIDR
  main.tf                  AMI lookup, key pair, security group, EC2 instance
  outputs.tf               public IP, SSH command, website URL
ansible/
  ansible.cfg              defaults: dev inventory, roles path, vault password file, SSH multiplexing
  site.yml                 entry point: 3 plays (baseline → nginx → smoke test)
  inventories/
    dev/
      hosts.ini            live EC2 host + full SSH connection settings
      group_vars/web/
        vars.yml           dev settings (plain text)
        vault.yml          dev secrets (AES256, ansible-vault)
    prod/
      hosts.ini            prod host + SSH settings (placeholder IP, see below)
      group_vars/web/
        vars.yml           prod settings
        vault.yml          prod secrets (AES256, ansible-vault)
  roles/
    common/                OS baseline: apt upgrade, baseline packages, safe reboot
      defaults/ tasks/ handlers/ meta/
    nginx/                 Nginx install, site config, custom page, protected status page
      defaults/ tasks/ handlers/ meta/ templates/
        templates/site.conf.j2   server block, security headers, /nginx_status
        templates/index.html.j2  custom page (env name, OS, host rendered in)
screenshots/               browser screenshot of the deployed page
```

## Infrastructure setup (Terraform)

| Resource | Details |
|---|---|
| AMI | Latest Canonical Ubuntu 24.04 LTS (`099720109477` owner filter), with `ignore_changes = [ami]` so new AMIs don't replace the server |
| Instance | `t3.micro` (free tier eligible in eu-north-1), public IP, encrypted 8 GB gp3 root volume, IMDSv2 enforced |
| Key pair | `ansible-nginx-ec2-key`, uploaded from local `~/.ssh/ansible-nginx-ec2.pub` |
| Security group | **22/tcp** from my public IP (`/32`) only. **80/tcp** from anywhere. All egress allowed so `apt` works. |

Restricting SSH to a single `/32` instead of `0.0.0.0/0` keeps port 22 hidden from internet-wide brute-force scanners. Only HTTP is public.

## Ansible design

### Playbook: `site.yml` (three plays)

| Play | Hosts | What it does |
|---|---|---|
| 1. Baseline OS configuration | `all` | Runs the `common` role |
| 2. Install and configure Nginx | `web` | Runs the `nginx` role |
| 3. Smoke test | `web`, delegated to `localhost` | From my machine, over the internet: homepage returns the custom page, `/nginx_status` returns **401** without credentials and **200** with the Vault credentials |

Play 3 tests from **outside** AWS, so it also proves that the security group and public IP work, not just that Nginx is running.

### Roles

**`common`**: OS baseline that any server would get.
| Task | Module |
|---|---|
| Refresh apt cache, `dist` upgrade | `apt` (`cache_valid_time` keeps reruns fast) |
| Install baseline packages (`curl`, `ca-certificates`, `unattended-upgrades`) | `apt` |
| Reboot only if `/var/run/reboot-required` exists **and** `common_reboot_allowed` is true | `stat` + `reboot` |
| Otherwise warn that a reboot is pending | `debug` |

**`nginx`**: the web server.
| Task | Module |
|---|---|
| Fail fast if the status password is missing or shorter than 12 characters | `assert` |
| Install `nginx` and `python3-passlib` | `apt` |
| Create the basic-auth user from the Vault password (`no_log: true`) | `community.general.htpasswd` |
| Render the server block (security headers, `server_tokens off`, `/nginx_status`) | `template` |
| Enable our site, disable the default site | `file` (link / absent) |
| Render the custom `index.html` | `template` |
| `nginx -t`: validate config before any reload | `command` (`changed_when: false`) |
| Start Nginx and enable it at boot | `service` |
| **Handler:** reload Nginx only when config or credentials change | `service: reloaded` |

Each role has `defaults/main.yml` that documents every variable it accepts. Environment-specific values override them from `group_vars`. This keeps the roles reusable on any Ubuntu host.

### Inventory and SSH configuration

`inventories/dev/hosts.ini` uses a readable host alias (`web-dev-01`) and sets every connection detail explicitly:

| Variable | Value | Why |
|---|---|---|
| `ansible_host` | EC2 public IP | from `terraform output public_ip` |
| `ansible_user` / `ansible_port` | `ubuntu` / `22` | default user on Canonical AMIs |
| `ansible_ssh_private_key_file` | `~/.ssh/ansible-nginx-ec2` | key-based, passwordless auth |
| `ansible_ssh_common_args` | `StrictHostKeyChecking=accept-new` | trusts a new host on first connect, **refuses if the key later changes** (MITM protection, unlike disabling host key checking) |
| | `ServerAliveInterval=30`, `ServerAliveCountMax=5` | keeps the session alive during long upgrades and reboots |
| | `IdentitiesOnly=yes` | offers only this key, not every key in the SSH agent |
| `ansible_ssh_timeout` / `ansible_ssh_retries` | `30` / `3` | tolerate a slow or rebooting host |
| `ansible_python_interpreter` | `/usr/bin/python3` | no interpreter discovery warnings |
| `ansible_become` / `ansible_become_method` | `true` / `sudo` | root for package and service changes |

`ansible.cfg` adds SSH connection reuse (`ControlMaster`/`ControlPersist`) and `pipelining` for speed.

### Environments (dev / prod)

Each environment has its own inventory directory. Ansible automatically loads the `group_vars` next to the inventory you choose:

```bash
ansible-playbook site.yml                                # dev (default in ansible.cfg)
ansible-playbook -i inventories/prod/hosts.ini site.yml  # prod
```

| Setting | dev | prod |
|---|---|---|
| `common_reboot_allowed` | `true` (reboot automatically) | `false` (only warn, so reboots happen in a change window) |
| `nginx_client_max_body_size` | `10m` | `2m` |
| `nginx_site_title` / `nginx_banner_colour` | "(dev)" / blue | plain / green |
| `vault_nginx_status_password` | dev secret | **different** prod secret |
| SSH key | `~/.ssh/ansible-nginx-ec2` | `~/.ssh/ansible-nginx-ec2-prod` |

Only **dev** is provisioned in this lab, to stay within the free tier. The prod inventory uses `203.0.113.10`, a reserved documentation address, as a placeholder. To use it, point it at a real prod instance; nothing else changes.

### Secrets: Ansible Vault

The only secret is the password for the `/nginx_status` page (Nginx `stub_status` metrics behind HTTP basic auth).

- Each environment has its own `group_vars/web/vault.yml`, **encrypted with AES256**. It is safe to commit; on GitHub it looks like `$ANSIBLE_VAULT;1.1;AES256 …`.
- Plain `vars.yml` points at the secret by name (`nginx_status_password: "{{ vault_nginx_status_password }}"`). You can see where a value comes from without decrypting anything. This is the `vault_` prefix convention from the Ansible docs.
- The vault password lives in `ansible/.vault_pass` (mode `600`, **git-ignored**). `ansible.cfg` reads it, so playbooks run without prompting.
- Tasks that handle the secret use `no_log: true`, so it never appears in output.
- The `nginx` role has **no default** for the password, and its `assert` fails the run if Vault didn't supply it.

```bash
ansible-vault view inventories/dev/group_vars/web/vault.yml   # read
ansible-vault edit inventories/dev/group_vars/web/vault.yml   # change a secret
ansible-vault rekey inventories/*/group_vars/web/vault.yml    # rotate the vault password
# without a .vault_pass file:
ansible-playbook site.yml --ask-vault-pass
```

## How to run it

### Prerequisites
- AWS CLI configured (`aws configure`), plus Terraform ≥ 1.5 and Ansible ≥ 2.14 with `community.general`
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
Put the public IP in `ansible/inventories/dev/hosts.ini` (`ansible_host=`). Then:
```bash
cd ansible
echo 'your-vault-password' > .vault_pass && chmod 600 .vault_pass
ansible web -m ping                 # confirm SSH key auth works
ansible-playbook site.yml --check   # dry run: show what would change
ansible-playbook site.yml
```

### 3. Validate
Open `http://<public_ip>` in a browser, or:
```bash
curl -I http://<public_ip>                                  # 200 OK
curl -o /dev/null -w '%{http_code}\n' http://<public_ip>/nginx_status   # 401
```
Play 3 runs these same checks automatically.

### Teardown
```bash
cd terraform && terraform destroy
```

## Idempotency

Every task describes a *desired state*, not a list of commands, so running the playbook again changes nothing unless the server has drifted. Real output from this deployment:

```
# first run of the role-based site.yml
PLAY RECAP  web-dev-01 : ok=19  changed=7  unreachable=0  failed=0  skipped=2
# second run
PLAY RECAP  web-dev-01 : ok=18  changed=0  unreachable=0  failed=0  skipped=2
```

`changed=0` on the second run shows the server already matches the playbook. If someone edits the page or the Nginx config by hand on the server, the next run puts the managed version back, which corrects configuration drift. The `htpasswd` module checks the existing hash, so the password is not rewritten on every run.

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

**Fix:** The `common` role checks for that file and uses the `reboot` module only when it exists. Ansible waits for SSH to come back, then continues. This also confirmed that Nginx comes back on its own after a reboot (`enabled: true`). In prod, `common_reboot_allowed: false` turns this into a warning instead.

### 4. `ansible-vault: error: unrecognized arguments: -q`
**Cause:** `ansible-vault encrypt` in ansible-core 2.16 has no quiet flag. The command failed, and the files were left in **plain text**.

**Fix:** Re-ran `ansible-vault encrypt <files>` and checked that each file starts with `$ANSIBLE_VAULT;1.1;AES256` **before** committing. **Lesson:** always check that a secrets file is encrypted before `git add`.

### 5. Host key prompt on first connection
A new EC2 instance has an unknown host key, which would stall Ansible at a yes/no prompt. Instead of disabling host key checking, the inventory uses `StrictHostKeyChecking=accept-new`. The first connection records the key, and a *changed* key is still rejected.

### Other checks
```bash
ssh -i ~/.ssh/ansible-nginx-ec2 ubuntu@<public_ip>      # can I reach it at all?
ansible web -m ping -vvv                                # verbose SSH debug
ansible-inventory --graph                               # what hosts/groups Ansible sees
ansible-inventory --host web-dev-01                     # merged vars for a host
sudo nginx -t && sudo systemctl status nginx            # on the server
sudo tail /var/log/nginx/error.log                      # on the server
```
Private key permissions must be `600` (`chmod 600 ~/.ssh/ansible-nginx-ec2`), or SSH refuses to use the key.
