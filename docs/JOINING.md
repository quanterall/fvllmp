# Joining the federation

The federation has no centre. A node joins by an agreement between two owners: you and any member who agrees to work
with your node. Nobody else approves it, and no traffic passes through anyone else.

`sudo bash fvllmp/setup.sh` does all of this for you, step by step ([GETTING-STARTED.md](GETTING-STARTED.md)). This
guide explains each step and the commands behind it, for doing them by hand or understanding them. Run the commands
as `fvllmp` in `/home/fvllmp/dgx-spark`. The Owner page, `https://<your node>:9240/`, does the same steps
in the browser, with an explanation on each.

## 1. Your owner key

Your node already has a key for its TLS with partners. Your own acts (accepting the Charter, accepting a partner,
changing keys) are signed with a second key, yours, encrypted with a passphrase only you know
([OWNER-KEY.md](OWNER-KEY.md)):

```
maintenance/owner.sh init "<your name>"
```

Keep the passphrase to yourself. Whoever operates the node, a person or a program, cannot sign for you without it.

## 2. The Charter

Read the Charter, [charter/CHARTER.md](charter/CHARTER.md). It is based on the Universal Declaration of Human Rights;
every owner accepts it, and partners must have accepted the same version.

```
maintenance/federation.sh charter accept
```

Versions follow each other and are accepted in turn: run it again until it says "already accepted". Then turn on the
check of each request against it:

```
maintenance/federation.sh charter mode enforce
```

A request the Charter refuses is answered as refused. You can see each refusal, and override one that was wrong, on
the Owner page; an override is signed with your owner key, and the Charter's core can't be overridden.

## 3. Reaching each other

Partners reach each other's gate on port **8402** (TLS, each certificate pinned by its fingerprint; there is no
certificate authority). Your node needs an address your partner can reach: a public address, or a VPN between the two
of you. The federation has no shared network; each pair arranges its own.

## 4. Finding a first partner

Any member can be your first partner. If you know none yet, open an issue on
[github.com/quanterall/fvllmp](https://github.com/quanterall/fvllmp/issues) titled "Joining: <your node's name>", saying
who you are and what your node is for. The owner of the federation's first node answers, and you agree on the next
steps directly, owner to owner. Don't put addresses or keys in the issue.

## 5. Exchanging cards

Both owners run three commands, and send each other the files over any channel: mail, a messenger, a USB stick. No
file carries a secret in clear.

1. **Cards:** `maintenance/join.sh card` writes `~/fvllmp-join/<node>.card.json`: your node's name, its gate's
   address, its certificate and your signed acceptance of the Charter. Send it to your partner. It also prints your
   certificate's **fingerprint**: read it out to your partner **by phone or in person**, never over the channel the
   card went on.
2. **Accept:** `maintenance/join.sh accept <their card>` checks their certificate and their Charter acceptance (the
   same version), then asks for the first 20 characters (five groups of four) of the fingerprint they read out. Only then does it trust
   their certificate and write a reply, with a member token encrypted to their certificate. Send them the reply.
3. **Finish:** `maintenance/join.sh finish <their reply>` opens the token with your node's key, sets their node as a
   peer, switches the federation on, and restarts vllm-proxy (a few seconds).

When both of you have finished, `maintenance/join.sh status` shows the link, and each node shows the other as
`available` on the dashboard.

[LAB-NODE.md](LAB-NODE.md), "Joining the federation", explains what each check protects against.

## 6. What your node lends and accepts

Joining lends nothing. You decide, and can change at any time:
- **Model slots** your partner may use when it is full: `maintenance/federation.sh lend <model> <slots>`, then
  `docker compose up -d --force-recreate vllm-proxy`. Your own users always come first.
- **Tasks** your partner may run on your node: on the owner's page of the task runner, `http://<your node>:9230/owner/`
  (accept or not, which images, limits). Tasks run in sandboxes, with no network unless you allow it.
- **Relaying** for partners of your partners: off unless you consent on the Owner page ([RELAY-DESIGN.md](RELAY-DESIGN.md)).

Contributions both ways are counted and balanced over time. Nothing is bought or sold.

## 7. Leaving

`maintenance/join.sh leave <name>` ends the link on your side: their token, their certificate and the peer entry go.
Your partner does the same on theirs. Other links are not affected.
