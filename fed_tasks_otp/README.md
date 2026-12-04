# fed_tasks: the federation task runner (OTP)

Runs other parties' tasks on this node under the owner's policy. The design is
in `docs/TASKS-DESIGN.md`; this file is how to build and install it.

| Module | Job |
|---|---|
| `fed_tasks_http` | the GA4GH TES subset (cowboy) |
| `fed_tasks_data` | the content-addressed data route: verified uploads, range downloads |
| `fed_tasks_policy` | the owner's rules, read on every use |
| `fed_tasks_sched` | admission, cancel, recovery; every state change goes through it |
| `fed_tasks_run` | one monitored process per task, driving Docker through a port |
| `fed_tasks_store` | tasks and data on disk |
| `fed_tasks_auth`, `fed_tasks_local` | who is asking: a local application (token), a peer (through the gate), the owner |
| `fed_tasks_remote` | sending a local application's task to a peer through this host's proxy, mirroring it, fetching its outputs |
| `fed_tasks_owner` | the owner's page and controls (`priv/owner.html`) |

## Build and test

```
cd fed_tasks_otp
rebar3 eunit
FED_TASKS_TEST_IMAGE=alpine@sha256:... rebar3 eunit   # one task in a real container too
rebar3 release
```

## Install (once per node; with sudo, one command at a time)

As for the CI runners: a service user with its own rootless Docker.
```
sudo useradd --system --create-home --home-dir /srv/fed-tasks --shell /usr/sbin/nologin --user-group fed-tasks
sudo chmod 750 /srv/fed-tasks
sudo loginctl enable-linger fed-tasks
```
Give it a subordinate ID range in `/etc/subuid` and `/etc/subgid` (65536 IDs, not overlapping any other), then:
```
sudo -u fed-tasks env XDG_RUNTIME_DIR=/run/user/$(id -u fed-tasks) dockerd-rootless-setuptool.sh install
sudo cp -a fed_tasks_otp/_build/default/rel/fed_tasks /srv/fed-tasks/rel
sudo chown -R fed-tasks:fed-tasks /srv/fed-tasks/rel
```
`/srv/fed-tasks/env` (mode 600, owned by fed-tasks), with the user's uid:
```
XDG_RUNTIME_DIR=/run/user/<uid>
DOCKER_HOST=unix:///run/user/<uid>/docker.sock
```
```
sudo install -m 644 fed_tasks_otp/fvllmp-fed-tasks.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now fvllmp-fed-tasks
```

## The owner's controls: the dashboard's Federation tasks tab

The FVLLMP dashboard (`:9200`, Routing & Inference → **Federation tasks**) shows this node's task runner page (the gate's owner port `:9230`, operator login only):

- **all tasks:** this node's applications' tasks (run here or sent to a peer) and tasks other nodes sent here, with Details and Cancel;
- **this node's applications:** create one (its token is shown once), a new token, remove; what each may run here, whether it may use peers, and its limits;
- **peers that may send tasks here:** Accept or Pause (effective on the next request), their images and limits;
- **images:** what this runner holds, and Pull by digest;
- **node limits:** tasks at once, and the memory kept for the models;
- **usage** per application and per peer.

Everything is stored in `/srv/fed-tasks/policy.json` (read on every request) and `/srv/fed-tasks/state/`. Without a policy the node takes no tasks.

```json
{
  "max_concurrent": 2,
  "keep_free_gb": 16,
  "local": {
    "labapp": {"images": ["registry.example/labapp-classify@sha256:<64 hex>"], "federate": true,
                "max_concurrent": 1, "max_cpus": 4, "max_ram_gb": 8, "max_disk_gb": 20,
                "max_seconds": 3600, "max_upload_gb": 2, "network": false}
  },
  "peers": {
    "dgx-a": {"accept": true, "images": ["registry.example/labapp-classify@sha256:<64 hex>"],
              "max_concurrent": 1, "max_cpus": 4, "max_ram_gb": 8, "max_disk_gb": 20,
              "max_seconds": 3600, "max_upload_gb": 2}
  }
}
```

- **Images are named by digest** and pulled beforehand (the Pull button). Nothing is pulled when a task arrives. DGX Sparks are arm64.
- **`keep_free_gb`:** a task starts only while this much memory stays free after its own limit, so the models are never pushed out.
- **Trust** (docs/TASKS-DESIGN.md section 2): applications by local token; peers through the gate with their member identity; the owner through the gate's owner port. `install.sh` makes the node's task key that binds the three.
