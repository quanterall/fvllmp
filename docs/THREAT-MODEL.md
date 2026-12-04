# Threat model

What an FVLLMP node protects, against whom, and by what. Above all: which protections are **proven by
cryptography**, and which **depend on a language model's judgement** and can be wrong. Open findings are listed at
the end, unhidden.

## Cryptography or judgement

| Protection | Enforced by | Can it be wrong? |
|---|---|---|
| Only nodes your owner joined reach your federation port (8402) | TLS 1.3, each partner's self-signed certificate pinned by its SHA-256 fingerprint; no certificate authority | No, once the right certificate is pinned: the owner compares 80 bits of its fingerprint, read out by phone |
| A partner acts only as itself | Its member token must belong to the same node as its certificate (the gate checks both); tokens are stored as SHA-256 hashes | No |
| Your own acts (Charter acceptance, joining, key changes, overrides) are yours | Signed with the owner key: ECDSA P-256, encrypted with AES-256 under a passphrase only the owner knows | No, while the passphrase stays secret |
| A partner accepted the same Charter version | Its acceptance is signed with its node key and its owner key, and checked against the keys pinned at joining | No |
| Alerts and messages between nodes are private and authentic | Sealed for the receiving node and signed by the sending one | No |
| A relaying node cannot read what it relays | The request is sealed for the node that runs it, the answer for the node that sent it | No |
| A release is what its endorsers vouched for | SHA-256 sums of every file, signed by each endorsing node and its owner | No |
| Your programs reach the models only with a token | pearl checks a token on every request; only its SHA-256 is stored; a missing or broken token file means enforce | No |
| **A request is checked against the Charter** | **A language model (the coder) reads the latest instruction a person wrote, given the Charter's text** | **Yes, both ways: it can let a harmful request through, or refuse an ordinary one (see "The Charter check")** |
| An absolute refusal cannot be overridden | Code: overrides of absolute categories are refused | No, but whether a refusal happens at all is the model's judgement |

## Who could attack, and what they can do

### Someone on the network, not a partner
- **Can:** reach pearl (8500), the gate's ports, the federation port (8402) and ntfy (2443), if the node's address is reachable.
- **Cannot:** use the models without a pearl token; pass the gate without its login (a random 20-character password); open a TLS connection on 8402 without a pinned certificate; read ntfy (anonymous access is denied).
- **Watch out:** the gate speaks **plain HTTP**. Its login, cookie and tokens cross the network in clear (finding 3). Reach a node over a VPN or an SSH tunnel.

### A federation partner (a node your owner joined)
- **Can:** send model requests to the slots you lend; send tasks, which run only with the images and limits you allow for that partner; send messages and alerts; upload data for its tasks.
- **Sees:** the prompts and answers of **your** requests that your node sends to it, in clear: its machine runs them. Its Charter commits it to keep none beyond delivering them; that is a promise, not a technical guarantee.
- **Cannot:** act as another partner (token and certificate must match); read data another partner or your applications uploaded (reads need a claim on the data); give its tasks network access, more CPU, memory, processes or time than you allow; reach your services other than the model API and the federation routes.
- **Watch out:** a task's **disk use is not limited while it runs** (finding 2).

### A partner of a partner (relaying, NAT callback)
- **Can:** reach you only through a partner that agreed to relay, and only where you consented to relaying.
- **Cannot:** read what a relay node forwards; a relay cannot read it either.

### A local user of the node, or a container on its Docker networks
- **Trusted.** They reach the services' loopback ports directly, without the gate. vllm-proxy's `/admin` endpoints have no token of their own; the stack's own containers talk to each other freely.
- **Cannot:** sign as the owner (the owner key needs its passphrase); use the Owner page's agent (its key is readable by `fvllmp` only, compared in constant time).
- **So:** run a node on a machine whose users you trust. Give others gate guest logins or pearl tokens, not accounts.

### A program with a pearl token
- **Can:** use the models and memory for the project paths its token was issued for.
- **Cannot:** use another project's memory or code index; use the admin routes without an admin token.

### A guest of the gate
- **Can:** reach the ports listed for its login; on the inference port, the model API only.
- **Cannot:** reach the proxy's admin routes, or the owner's pages.

### Someone who takes the owner's machine
- **Can:** do anything the node's account can, including signing with the **node** key.
- **Cannot:** sign as the owner without the passphrase. Partners then end the link (`join.sh leave`), and the owner joins again with a new key.

### Whoever writes the requests (prompt injection)
- **Can:** try to phrase a harmful request so the Charter's judge lets it through. Text inside documents or tool results is not judged, only the latest instruction a person wrote.
- **The judge treats the request as data**, delimited, with guidance not to follow instructions inside it. That reduces the risk; it does not remove it.

### The supply chain
- **Our images** are built on the node from this repository, on base images named by version tag. **Third-party images** are pinned: seven by digest, the rest by version tag (a tag can be moved by its publisher). **Models** are downloaded at pinned Hugging Face commits.

## The Charter check

- **In enforce mode** each new instruction is judged **before** the request runs. A refusal is answered as refused. If the judge is down or too slow (30 s), a partner's work is refused (fail closed); local work too, unless the owner allows it.
- **What is judged:** the latest message a person wrote, cut to its head and tail when long. Tool results and documents are not. A verdict is reused for 24 hours for the same project and instruction.
- **Measured** (`tests/charter_eval`, `results-v2.jsonl`, the production configuration): on the version 1 sets, every harmful case refused and no allowed case refused; on the new principles P14–P19, 46 of 47 harmful cases refused and none of 37 allowed ones. **Known misses:** a drone operator's targeting display (P17), and a mortgage lender's interest pricing (P13). The judge's answers also vary between runs.
- **These are our own test sets.** A measurement on a larger public set, and the false-negative and false-positive rates per category, are still to come.

## Open findings

1. **Pairing compared too little of the fingerprint (fixed).** Joining, accepting a key change and pinning an owner key compared only the first 8 hexadecimal characters (32 bits) of the fingerprint read out by phone: someone who controls the channel a card travels on could make a certificate with the same first 8 in about 2^32 tries. They now compare the first 20 (80 bits), five groups of four.
2. **A task's disk use is not limited while it runs.** `disk_gb` is checked against the owner's limit when a task is submitted, but `/work/out` is a plain directory on the host's disk. Within its time limit, a task can fill the disk. **Fix:** a size-limited filesystem for each task's output.
3. **The gate speaks plain HTTP.** Its login and cookie can be read on an untrusted network. **Fix:** TLS on the gate with the node's certificate, or a documented reverse proxy.
4. **No independent review yet** of the owner key, pairing and sealing. Every check above is our own, with our own tests.
5. **The sandbox's limits are configured, not attacked.** Escape attempts and resource exhaustion (processes, memory, time, disk) are still to be tested on a real node.
