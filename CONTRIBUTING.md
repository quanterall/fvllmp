# Contributing

Thank you for helping. FVLLMP is a set of services in one Docker Compose stack: Erlang/OTP applications (pearl,
vllm-proxy, the memory proxy, the dashboard, the federation task runner) and Python memory backends. The README
explains how to run it.

## Before you open a pull request

```sh
(cd pearl_erl && rebar3 eunit)
(cd vllm_proxy_otp && rebar3 eunit)
(cd fed_tasks_otp && rebar3 eunit)
(cd stack_dashboard && rebar3 eunit)
bash tests/join/run.sh                 # joining, in sandboxes
bash tests/federation_sim/run.sh       # the federation, simulated (Docker)
```

On a running node, `python3 tests/l1/l1_suite.py` checks every component.

- **Add a test with every change,** and check that it fails without the change.
- **Write like the code around you:** its naming, its comment density, its idioms. Comments say why, not what.
- **One change per pull request,** with what changed and why, and how you checked it.
- **No secrets, internal addresses or private data** in code, tests or documents.
- **Changes to the federation's protocols** affect every node: say how a node with the old version and one with the
  new keep working together.

## The Charter

Changes to the Charter itself follow its own process (`docs/CHARTER-AMENDING.md`), not a pull request alone.

## Reporting a bug

Open an issue with what you did, what you expected, what happened instead, and the commit. For security problems,
see [SECURITY.md](SECURITY.md) instead.

## Licence

FVLLMP is licensed under the Apache License 2.0. By contributing, you agree that your contribution is licensed under
it too (section 5 of the licence).
