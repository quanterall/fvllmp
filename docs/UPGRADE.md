# Upgrading and rolling back a node

Back up first, upgrade with one command, check, and know how to go back. Run the commands as a user with `sudo`.

## 1. Before an upgrade: back up

What a node cannot get back from the repository:

| What | Where | Why |
|---|---|---|
| Secrets and settings | `/home/fvllmp/dgx-spark/.env` | tokens, the gate login, the node's name and address |
| The federation | `/home/fvllmp/dgx-spark/vllm_proxy_otp/federation/` | the node's key and certificate, partners' pinned certificates and owner keys, member tokens, Charter acceptances, `local.config` |
| The owner key (encrypted) | `/home/fvllmp/.config/fvllmp/` | your owner key, the Owner page's key, the test application's token |
| pearl's tokens | `/home/fvllmp/dgx-spark/pearl_erl/auth/` | which programs may use the models |
| The gate's logins | `/home/fvllmp/dgx-spark/ui_gate/` (its untracked files) | the operator's and guests' logins |
| The task runner | `/srv/fed-tasks/` | its policy, its tasks, the data partners uploaded |
| Agent memory and proxy state | the Docker volumes `task_memory_data`, `mem0_data`, `letta_data`, `letta_server_data`, `lightrag_data`, `graphiti_data`, `falkordb_data`, `trajrag_data`, `codebase_data`, `openmemory_data`, `openmemory_qdrant_data`, `proxy_state`, `proxy_data` | what the memory learned; usage and limits |

The files are small, so copy them to a place only you can reach:

```
sudo tar -czf /root/fvllmp-backup-$(date +%F).tar.gz \
  /home/fvllmp/dgx-spark/.env \
  /home/fvllmp/dgx-spark/vllm_proxy_otp/federation \
  /home/fvllmp/.config/fvllmp \
  /home/fvllmp/dgx-spark/pearl_erl/auth \
  /home/fvllmp/dgx-spark/ui_gate \
  /srv/fed-tasks
```

The volumes can be large. To keep one, stop what uses it and copy it out, for example:

```
docker run --rm -v dgx-spark_task_memory_data:/v -v /root:/out alpine tar -czf /out/task_memory_data.tar.gz -C /v .
```

The models need no backup: they are downloaded again at the commits in `installer/models.lock`.

## 2. Upgrade

**A node installed from a clone** (`setup.sh` or `installer/install.sh`; `~/fvllmp` is your clone):

```
cd ~/fvllmp
git pull
sudo bash ~/fvllmp/setup.sh install
```

It sees that the clone moved on, asks, then upgrades:
- the source;
- the images whose source changed, rebuilt;
- the services whose image or configuration changed, each waited on until healthy;
- the task runner and the Owner page, installed again.

`.env` gains new settings and keeps every value. Your keys, certificates, tokens and data are never touched.

**A node set up by hand, without the installer:**

```
cd /home/fvllmp/dgx-spark
git pull
./deploy.sh
```

`deploy.sh` rebuilds and restarts the stack in stages, each checked healthy. The task runner and the Owner page are
separate: rebuild them (`rebar3 tar` in `fed_tasks_otp` and `owner_agent_otp`) and install them again with their
`install.sh`.

**A new Charter version** may come with an upgrade. Your node keeps working under the versions you accepted until you
accept the new one: `sudo bash ~/fvllmp/setup.sh charter`.

## 3. After an upgrade: check

```
sudo bash ~/fvllmp/setup.sh status
sudo -u fvllmp bash -c 'cd /home/fvllmp/dgx-spark && python3 tests/l1/l1_suite.py --quick'
```

`status` shows the version, the owner key, the Charter and your partners. The L1 suite (`--quick`: the fast checks) checks every component: the
models, the memory, pearl, the proxy, the federation and the task runner.

## 4. Roll back

**A node from a clone, or set up by hand:** go back to the previous version with git, and deploy it:

```
cd /home/fvllmp/dgx-spark
git log --oneline -5
git checkout <the previous commit or tag>
./deploy.sh
```

Then install the task runner and the Owner page of that version again, as in section 2.

- **The installer does not roll back a clone.** It only fast-forwards the node's copy, so pointing it at an older
  commit changes nothing. Use git as above.
- **A node from a release directory:** run the older release's `install.sh --upgrade --allow-downgrade`.

**If data no longer fits the older version:** restore the backup from section 1. Stop the stack first
(`docker compose stop`), put the files back, then start it again.

**Charter versions are not rolled back.** An acceptance you signed stays signed. To stop using a version, retire it:
`maintenance/federation.sh charter retire <hash>`.
